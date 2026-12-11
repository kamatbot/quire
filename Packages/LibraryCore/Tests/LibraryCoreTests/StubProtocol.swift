// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import Synchronization

/// Serves canned bodies by host or `host/pathPrefix`; records requested URLs.
final class StubProtocol: URLProtocol {
    private static let state = Mutex<(bodies: [String: Data], requests: [String])>(([:], []))
    private static let isolatedState = Mutex<[String: (bodies: [String: Data], requests: [String])]>([:])

    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        return URLSession(configuration: config)
    }

    /// Per-test isolated session so parallel test suites never collide on shared stub state.
    static func isolated(_ bodies: [String: Data]) -> (session: URLSession, requested: @Sendable () -> [String]) {
        let id = UUID().uuidString
        isolatedState.withLock { $0[id] = (bodies, []) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        config.httpAdditionalHeaders = ["X-Stub-ID": id]
        return (URLSession(configuration: config), { isolatedState.withLock { $0[id]?.requests ?? [] } })
    }

    static func set(_ bodies: [String: Data]) { state.withLock { $0.bodies = bodies } }
    static func get(_ host: String) -> Data? { state.withLock { $0.bodies[host] } }
    static func requested() -> [String] { state.withLock { $0.requests } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let stubID = request.value(forHTTPHeaderField: "X-Stub-ID")
        let host = url.host() ?? ""
        let hostPath = host + url.path()
        let decoded = url.absoluteString.removingPercentEncoding ?? url.absoluteString

        func match(_ bodies: [String: Data]) -> Data? {
            if let hit = bodies.keys.filter({ $0.contains("/") && hostPath.hasPrefix($0) })
                .max(by: { $0.count < $1.count }) {
                return bodies[hit]
            }
            return bodies[host]
        }

        let body: Data? = if let stubID {
            Self.isolatedState.withLock { map in
                map[stubID]?.requests.append(decoded)
                return map[stubID].flatMap { match($0.bodies) }
            }
        } else {
            Self.state.withLock { s in
                s.requests.append(decoded)
                return match(s.bodies)
            }
        }

        guard let body else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
