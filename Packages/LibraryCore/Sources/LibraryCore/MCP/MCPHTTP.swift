// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import Network
import Synchronization

/// Streamable-HTTP transport for `MCPServer`, the smallest useful subset: `POST /mcp` with a JSON-RPC body, a JSON reply,
/// one request per connection. Loopback only, bearer token required, browser origins refused (DNS-rebinding defence).
public final class MCPHTTP: Sendable {
    public static let defaultPort: UInt16 = 7457
    static let maxHeader = 16 * 1024, maxBody = 21 << 20 // a 15 MB set_cover image is 20 MB as base64, plus its JSON

    private let server: MCPServer
    private let token: @Sendable () -> String?
    private let port: UInt16
    private let listener = Mutex<NWListener?>(nil)
    private let boundPort = Mutex<UInt16>(0)
    private static let queue = DispatchQueue(label: "quire.mcp")

    /// `token` is read on every request, so a regenerated token applies at once. `port` other than the default is for tests
    /// (0 picks a free one).
    public init(server: MCPServer, port: UInt16 = MCPHTTP.defaultPort, token: @escaping @Sendable () -> String?) {
        self.server = server; self.port = port; self.token = token
    }

    public var isRunning: Bool { listener.withLock { $0 != nil } }

    /// Starts listening on 127.0.0.1 and returns the port once it is ready; throws if the port is taken.
    @discardableResult public func start() async throws -> UInt16 {
        stop()
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port) ?? .any)
        let l = try NWListener(using: params)
        l.newConnectionHandler = { [self] c in self.serve(c) }
        let done = Mutex(false)
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
            l.stateUpdateHandler = { state in
                let finish: (Result<Void, Error>) -> Void = { r in
                    if done.withLock({ let was = $0; $0 = true; return !was }) { k.resume(with: r) }
                }
                switch state {
                case .ready: finish(.success(()))
                case .failed(let e): finish(.failure(e)); l.cancel()
                case .cancelled: finish(.failure(CancellationError()))
                default: break
                }
            }
            l.start(queue: Self.queue)
        }
        boundPort.withLock { $0 = l.port?.rawValue ?? port }
        listener.withLock { $0 = l }
        return boundPort.withLock { $0 }
    }

    public func stop() {
        listener.withLock { $0?.cancel(); $0 = nil }
    }

    // MARK: - One connection

    private func serve(_ c: NWConnection) {
        c.start(queue: Self.queue)
        // ponytail: a fixed 10 s per request against stalled clients, no connection cap; fine for one local agent.
        Self.queue.asyncAfter(deadline: .now() + 10) { c.cancel() }
        Task { [self] in
            let (status, headers, body) = await respond(c)
            var head = "HTTP/1.1 \(status) \(Self.reason(status))\r\nContent-Length: \(body.count)\r\nConnection: close\r\n"
            if !body.isEmpty { head += "Content-Type: application/json\r\n" }
            for (k, v) in headers { head += "\(k): \(v)\r\n" }
            c.send(content: Data((head + "\r\n").utf8) + body, contentContext: .finalMessage, isComplete: true,
                   completion: .contentProcessed { _ in c.cancel() })
        }
    }

    private func respond(_ c: NWConnection) async -> (Int, [String: String], Data) {
        // Headers first: method, path, origin and token are all decided before a body byte is read.
        var buf = Data()
        let end = Data("\r\n\r\n".utf8)
        while buf.range(of: end) == nil {
            if buf.count > Self.maxHeader { return (431, [:], Data()) }
            guard let chunk = await Self.receive(c) else { return (400, [:], Data()) }
            buf += chunk
        }
        let split = buf.range(of: end)!
        let lines = String(decoding: buf[..<split.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let start = lines[0].split(separator: " ")
        guard start.count == 3, start[2].hasPrefix("HTTP/1.") else { return (400, [:], Data()) }
        var h: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { return (400, [:], Data()) }
            let k = line[..<colon].lowercased()
            if h[k] != nil { return (400, [:], Data()) } // a repeated header could smuggle a second origin or token
            h[k] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        guard start[1] == "/mcp" else { return (404, [:], Data()) }
        guard start[0] == "POST" else { return (405, ["Allow": "POST"], Data()) }
        let port = boundPort.withLock { $0 }
        // DNS rebinding: a page on evil.example resolving to 127.0.0.1 still sends its own Host.
        guard let host = h["host"], host == "127.0.0.1:\(port)" || host == "localhost:\(port)" else { return (421, [:], Data()) }
        if let origin = h["origin"], origin != "http://127.0.0.1:\(port)", origin != "http://localhost:\(port)" {
            return (403, [:], Data())
        }
        guard let expected = token(), !expected.isEmpty, let given = h["authorization"], given.hasPrefix("Bearer "),
              Self.equal(String(given.dropFirst(7)), expected) else {
            return (401, ["WWW-Authenticate": "Bearer"], Data())
        }
        guard h["transfer-encoding"] == nil else { return (501, [:], Data()) }
        guard (h["content-type"] ?? "").lowercased().hasPrefix("application/json") else { return (415, [:], Data()) }
        guard let length = h["content-length"].flatMap({ Int($0) }), length >= 0 else { return (411, [:], Data()) }
        guard length <= Self.maxBody else { return (413, [:], Data()) }
        var body = Data(buf[split.upperBound...])
        while body.count < length {
            guard let chunk = await Self.receive(c) else { return (400, [:], Data()) }
            body += chunk
        }
        guard body.count == length else { return (400, [:], Data()) }
        guard let out = await server.handle(body) else { return (202, [:], Data()) }
        return (200, [:], out)
    }

    private static func receive(_ c: NWConnection) async -> Data? {
        await withCheckedContinuation { k in
            c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, error in
                k.resume(returning: error == nil ? data : nil)
            }
        }
    }

    /// Constant time for equal-length input (the length itself is not secret).
    static func equal(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        return zip(x, y).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
    }

    private static func reason(_ status: Int) -> String {
        switch status {
        case 200: "OK"; case 202: "Accepted"; case 400: "Bad Request"; case 401: "Unauthorized"; case 403: "Forbidden"
        case 404: "Not Found"; case 405: "Method Not Allowed"; case 411: "Length Required"; case 413: "Content Too Large"
        case 415: "Unsupported Media Type"; case 421: "Misdirected Request"; case 431: "Request Header Fields Too Large"; default: "Not Implemented"
        }
    }
}
