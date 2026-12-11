// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import GRDB
import Network
import Testing
@testable import LibraryCore

@Suite(.serialized) struct MCPTests {
    typealias Obj = [String: Any]

    /// A library with three books: a wizard story, a space story, and one with progress.
    func seeded() async throws -> (Library, MCPServer, [String]) {
        let library = try Library(root: Fixtures.tempDir())
        let books = [
            BookMetadata(title: "The Wizard Boy", authors: [Person(name: "Ann Writer")], description: "A boy is whisked away by a wizard and his aunt.",
                         tags: ["Fantasy"], series: "Boy Cycle", seriesIndex: 1),
            BookMetadata(title: "Star Harbor", authors: [Person(name: "Bob Author")], description: "Pilots race past a comet.", tags: ["SciFi"]),
            BookMetadata(title: "Quiet River", authors: [Person(name: "Ann Writer")], description: "A fisherman remembers.", tags: ["Fantasy"]),
        ]
        let ids = try await library.pool.write { db in
            try books.map { try Library.insertBook(db, metadata: $0, format: .epub, fileSHA: UUID().uuidString, fileSize: 1,
                                                   coverSHA: nil, manifest: nil, hlc: library.clock.now()) }
        }
        return (library, MCPServer(library: library), ids)
    }

    func rpc(_ s: MCPServer, _ method: String, _ params: Obj = [:], id: Int = 1) async throws -> Obj {
        let body = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "method": method, "params": params])
        let out = try #require(await s.handle(body))
        return try #require(try JSONSerialization.jsonObject(with: out) as? Obj)
    }

    /// Calls a tool and decodes the JSON text of its result.
    func tool(_ s: MCPServer, _ name: String, _ args: Obj) async throws -> (value: Obj, isError: Bool) {
        let r = try await rpc(s, "tools/call", ["name": name, "arguments": args])
        let result = try #require(r["result"] as? Obj)
        let text = try #require((result["content"] as? [Obj])?.first?["text"] as? String)
        let json = try JSONSerialization.jsonObject(with: Data(text.utf8))
        return (json as? Obj ?? ["list": json], result["isError"] as? Bool ?? true) // list_* tools return arrays
    }

    @Test func handshakeAndToolList() async throws {
        let (_, s, _) = try await seeded()
        let r = try await rpc(s, "initialize", ["protocolVersion": "2025-03-26"])
        let result = try #require(r["result"] as? Obj)
        #expect(result["protocolVersion"] as? String == "2025-03-26")
        #expect((result["serverInfo"] as? Obj)?["name"] as? String == "quire")
        let unknownVersion = try await rpc(s, "initialize", ["protocolVersion": "1999-01-01"])
        #expect((unknownVersion["result"] as? Obj)?["protocolVersion"] as? String == "2025-06-18")

        let note = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "method": "notifications/initialized"])
        #expect(await s.handle(note) == nil)
        #expect(try await rpc(s, "ping")["result"] != nil)

        let tools = try #require((try await rpc(s, "tools/list")["result"] as? Obj)?["tools"] as? [Obj])
        #expect(Set(tools.compactMap { $0["name"] as? String }) == ["search_books", "get_book", "list_authors", "list_series", "list_tags",
                                                                     "list_collections", "update_books", "set_cover", "create_collection",
                                                                     "add_to_collection", "remove_from_collection"])
        for t in tools { #expect((t["inputSchema"] as? Obj)?["type"] as? String == "object" && (t["description"] as? String)?.isEmpty == false) }
    }

    @Test func protocolErrors() async throws {
        let (_, s, _) = try await seeded()
        #expect(((try await rpc(s, "nope")["error"]) as? Obj)?["code"] as? Int == -32601)
        #expect(((try await rpc(s, "tools/call", ["name": "nope"])["error"]) as? Obj)?["code"] as? Int == -32602)
        let bad = try #require(await s.handle(Data("{not json".utf8)))
        #expect(((try JSONSerialization.jsonObject(with: bad) as? Obj)?["error"] as? Obj)?["code"] as? Int == -32700)
    }

    @Test func searchFindsByDescriptionAndFilters() async throws {
        let (_, s, ids) = try await seeded()
        let (hit, err) = try await tool(s, "search_books", ["query": "wizard", "include_description": true])
        #expect(!err && hit["total"] as? Int == 1)
        let book = try #require((hit["books"] as? [Obj])?.first)
        #expect(book["id"] as? String == ids[0] && (book["description"] as? String)?.contains("aunt") == true)
        // Filters combine: Ann's books tagged Fantasy are two; adding a status that nobody has leaves none.
        #expect(try await tool(s, "search_books", ["author": "Ann Writer", "tag": "Fantasy"]).value["total"] as? Int == 2)
        #expect(try await tool(s, "search_books", ["author": "Ann Writer", "status": "reading"]).value["total"] as? Int == 0)
        #expect(try await tool(s, "search_books", ["status": "bogus"]).isError)
        #expect(try await tool(s, "get_book", ["id": ids[1]]).value["title"] as? String == "Star Harbor")
        let tags = try #require(try await tool(s, "list_tags", [:]).value["list"] as? [Obj])
        #expect(tags.map { $0["name"] as? String } == ["Fantasy", "SciFi"] && tags[0]["books"] as? Int == 2)
    }

    @Test func dryRunWritesNothingRealRunSyncs() async throws {
        let (library, s, ids) = try await seeded()
        try await library.pool.write { try $0.execute(sql: "UPDATE book SET dirty = 0") }
        func hlc(_ id: String) async throws -> String {
            try await library.pool.read { try String.fetchOne($0, sql: "SELECT hlc FROM book WHERE id = ?", arguments: [id])! }
        }
        let args: Obj = ["ids": [ids[0], "missing"], "set": ["title": "The Wizard's Boy", "series": NSNull()],
                         "add_tags": ["Kids"], "remove_tags": ["Fantasy"]]
        let hlcBefore = try await hlc(ids[0])

        let (dry, _) = try await tool(s, "update_books", args.merging(["dry_run": true]) { $1 })
        #expect(dry["unknown_ids"] as? [String] == ["missing"])
        let after = try #require(((dry["books"] as? [Obj])?.first)?["after"] as? Obj)
        #expect(after["title"] as? String == "The Wizard's Boy" && after["tags"] as? [String] == ["Kids"])
        #expect(try await library.metadata(of: ids[0])?.title == "The Wizard Boy")
        #expect(try await hlc(ids[0]) == hlcBefore)
        #expect(try await library.pool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM book WHERE dirty = 1") } == 0)

        let (real, err) = try await tool(s, "update_books", args)
        #expect(!err && real["changed"] as? Int == 1)
        let m = try #require(try await library.metadata(of: ids[0]))
        #expect(m.title == "The Wizard's Boy" && m.series == nil && m.seriesIndex == nil && m.tags == ["Kids"])
        #expect(try await hlc(ids[0]) > hlcBefore)
        #expect(try await library.pool.read { try Bool.fetchOne($0, sql: "SELECT dirty FROM book WHERE id = ?", arguments: [ids[0]]) } == true)
        // The search index follows the edit.
        #expect(try await tool(s, "search_books", ["query": "kids"]).value["total"] as? Int == 1)
        #expect(try await tool(s, "update_books", ["ids": []]).isError)
    }

    /// JSON 0 and 1 are numbers, not booleans: series_index 1 and offset 0 must be accepted, true must not.
    @Test func zeroAndOneAreNumbers() async throws {
        let (_, s, ids) = try await seeded()
        for i in [0, 1] {
            let (r, err) = try await tool(s, "update_books", ["ids": [ids[1]], "set": ["series": "Harbor", "series_index": i], "dry_run": true])
            #expect(!err && (((r["books"] as? [Obj])?.first)?["after"] as? Obj)?["series_index"] as? Double == Double(i))
        }
        #expect(try await tool(s, "update_books", ["ids": [ids[1]], "set": ["series_index": true]]).isError)
        #expect(try await tool(s, "search_books", ["offset": 0, "limit": 1]).value["total"] as? Int == 3)
        #expect(try await tool(s, "search_books", ["limit": true]).isError)
    }

    @Test func collections() async throws {
        let (library, s, ids) = try await seeded()
        let cid = try #require(try await tool(s, "create_collection", ["name": "Shelf"]).value["id"] as? String)
        let added = try await tool(s, "add_to_collection", ["collection_id": cid, "book_ids": [ids[0], ids[1], "nope"]]).value
        #expect(added["added"] as? Int == 2 && added["unknown_ids"] as? [String] == ["nope"])
        #expect(try await library.collectionIDs(containing: ids[0]) == [cid])
        #expect(try await tool(s, "search_books", ["collection_id": cid]).value["total"] as? Int == 2)
        _ = try await tool(s, "remove_from_collection", ["collection_id": cid, "book_ids": [ids[0]]])
        #expect(try await library.collectionIDs(containing: ids[0]).isEmpty)
        #expect(try await tool(s, "add_to_collection", ["collection_id": "x", "book_ids": [ids[0]]]).isError)
    }

    @Test func coverFilterAndSetCover() async throws {
        let (library, s, ids) = try await seeded()
        try await library.pool.write { try $0.execute(sql: "UPDATE book SET dirty = 0") }
        let hlcBefore = try await library.pool.read { try String.fetchOne($0, sql: "SELECT hlc FROM book WHERE id = ?", arguments: [ids[0]])! }

        #expect(try await tool(s, "search_books", ["has_cover": false]).value["total"] as? Int == 3)
        #expect(try await tool(s, "search_books", ["has_cover": true]).value["total"] as? Int == 0)
        #expect(try await tool(s, "get_book", ["id": ids[0]]).value["has_cover"] as? Bool == false)
        #expect(try await tool(s, "search_books", ["has_cover": 1]).isError)

        let b64 = Fixtures.png(width: 400, height: 600, seed: 3).base64EncodedString()
        let (r1, err1) = try await tool(s, "set_cover", ["id": ids[0], "image_base64": b64])
        #expect(!err1 && r1["has_cover"] as? Bool == true)
        let sha = try #require(r1["cover_sha"] as? String)
        #expect(FileManager.default.fileExists(atPath: library.coverURL(sha: sha, size: .grid).path))

        let (r2, err2) = try await tool(s, "set_cover", ["id": ids[1], "image_base64": "data:image/png;base64,\(b64)"])
        #expect(!err2 && r2["has_cover"] as? Bool == true)

        #expect(try await tool(s, "search_books", ["has_cover": false]).value["total"] as? Int == 1)
        #expect(try await tool(s, "search_books", ["has_cover": true]).value["total"] as? Int == 2)
        #expect(try await tool(s, "get_book", ["id": ids[0]]).value["has_cover"] as? Bool == true)
        let (hlcAfter, dirty) = try await library.pool.read { db -> (String, Bool) in
            let row = try Row.fetchOne(db, sql: "SELECT hlc, dirty FROM book WHERE id = ?", arguments: [ids[0]])!
            return (row["hlc"], row["dirty"])
        }
        #expect(hlcAfter > hlcBefore && dirty == true)

        #expect(try await tool(s, "set_cover", ["id": ids[2], "image_base64": "not-base64!!!"]).isError)
        #expect(try await tool(s, "set_cover", ["id": ids[2], "image_base64": Data("not an image".utf8).base64EncodedString()]).isError)
        #expect(try await tool(s, "set_cover", ["id": "missing", "image_base64": b64]).isError)
    }

    @Test func httpAuthOriginAndMethod() async throws {
        let (_, s, _) = try await seeded()
        let http = MCPHTTP(server: s, port: 0) { "secret-token" }
        let port = try await http.start()
        defer { http.stop() }
        func post(_ headers: [String: String], method: String = "POST", body: String = #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#) async throws -> Int {
            var r = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/mcp")!)
            r.httpMethod = method
            r.httpBody = method == "POST" ? Data(body.utf8) : nil
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
            return (try await URLSession.shared.data(for: r).1 as! HTTPURLResponse).statusCode
        }
        let auth = ["Authorization": "Bearer secret-token"]
        #expect(try await post(auth) == 200)
        #expect(try await post([:]) == 401)
        #expect(try await post(["Authorization": "Bearer wrong"]) == 401)
        #expect(try await post(auth.merging(["Origin": "https://evil.example"]) { $1 }) == 403)
        #expect(try await post(auth.merging(["Origin": "http://localhost:\(port)"]) { $1 }) == 200)
        #expect(try await post(auth, method: "GET") == 405)
        // Raw requests: a rebinding page's Host, and a repeated header, are refused before the token is checked.
        func raw(_ head: String) async throws -> String {
            let c = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
            c.start(queue: .global())
            defer { c.cancel() }
            let body = #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#
            let req = "POST /mcp HTTP/1.1\r\n\(head)Authorization: Bearer secret-token\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"
            c.send(content: Data(req.utf8), completion: .idempotent)
            let data: Data? = await withCheckedContinuation { k in
                c.receive(minimumIncompleteLength: 12, maximumLength: 4096) { d, _, _, _ in k.resume(returning: d) }
            }
            return String(decoding: (data ?? Data()).prefix(12), as: UTF8.self)
        }
        #expect(try await raw("Host: 127.0.0.1:\(port)\r\n") == "HTTP/1.1 200")
        #expect(try await raw("Host: evil.example\r\n") == "HTTP/1.1 421")
        #expect(try await raw("") == "HTTP/1.1 421")
        #expect(try await raw("Host: 127.0.0.1:\(port)\r\nOrigin: http://localhost:\(port)\r\nOrigin: https://evil.example\r\n") == "HTTP/1.1 400")
        #expect(MCPHTTP.equal("abc", "abc") && !MCPHTTP.equal("abc", "abd") && !MCPHTTP.equal("abc", "ab"))
    }
}
