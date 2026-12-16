// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import GRDB

/// Model Context Protocol server core: JSON-RPC 2.0 in, JSON-RPC 2.0 out, no transport. `MCPHTTP` carries it over HTTP.
/// Tools read and write through the same `Library` APIs the UI uses, so edits sync and the open window updates live.
public final class MCPServer: Sendable {
    let library: Library
    static let supported = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

    public init(library: Library) { self.library = library }

    struct ToolError: Error { let message: String }
    /// JSON built from JSONSerialization values, moved across a GRDB read closure.
    struct Box: @unchecked Sendable { let value: Any }
    typealias Obj = [String: Any]

    /// One JSON-RPC request in, its response out; nil for a notification (no `id`), which gets no reply.
    public func handle(_ body: Data) async -> Data? {
        guard let parsed = try? JSONSerialization.jsonObject(with: body) else { return reply(nil, error: -32700, "Parse error") }
        guard let req = parsed as? Obj, let method = req["method"] as? String else {
            return reply(nil, error: -32600, "Invalid Request")
        }
        guard let id = req["id"], !(id is NSNull) else { return nil }
        guard id is String || id is NSNumber else { return reply(nil, error: -32600, "Invalid Request") }
        let params = req["params"] as? Obj ?? [:]
        switch method {
        case "initialize":
            let asked = params["protocolVersion"] as? String ?? ""
            return reply(id, result: ["protocolVersion": Self.supported.contains(asked) ? asked : "2025-06-18",
                                      "capabilities": ["tools": Obj()], "serverInfo": ["name": "quire", "version": "1"],
                                      "instructions": "Quire is the user's ebook library. Use search_books to find books, update_books to fix metadata (dry_run first for bulk edits)."] as Obj)
        case "ping": return reply(id, result: Obj())
        case "tools/list": return reply(id, result: ["tools": Tools.all] as Obj)
        case "tools/call":
            guard let name = params["name"] as? String, Tools.names.contains(name) else {
                return reply(id, error: -32602, "Unknown tool")
            }
            if let a = params["arguments"], !(a is Obj) { return reply(id, error: -32602, "arguments must be an object") }
            do {
                let out = try await call(name, Args(params["arguments"] as? Obj ?? [:]))
                return reply(id, result: toolResult(out, isError: false))
            } catch let e as ToolError {
                return reply(id, result: toolResult(["error": e.message], isError: true))
            } catch {
                return reply(id, result: toolResult(["error": "\(error.localizedDescription)"], isError: true))
            }
        default: return reply(id, error: -32601, "Method not found")
        }
    }

    private func toolResult(_ value: Any, isError: Bool) -> Obj {
        ["content": [["type": "text", "text": Self.json(value)]], "isError": isError]
    }

    static func json(_ value: Any) -> String {
        let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data ?? Data("null".utf8), as: UTF8.self)
    }

    private func reply(_ id: Any?, result: Any) -> Data? {
        try? JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id ?? NSNull(), "result": result] as Obj)
    }

    private func reply(_ id: Any?, error code: Int, _ message: String) -> Data? {
        try? JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id ?? NSNull(),
                                                      "error": ["code": code, "message": message] as Obj] as Obj)
    }

    // MARK: - Argument parsing (the agent's JSON is untrusted: every field is type-checked)

    struct Args {
        let d: Obj
        init(_ d: Obj) { self.d = d }

        func has(_ k: String) -> Bool { d[k] != nil }
        func string(_ k: String) throws -> String? {
            guard let v = d[k], !(v is NSNull) else { return nil }
            guard let s = v as? String else { throw ToolError(message: "'\(k)' must be a string") }
            return s
        }
        func int(_ k: String, default def: Int, in range: ClosedRange<Int>) throws -> Int {
            guard let v = d[k], !(v is NSNull) else { return def }
            guard let n = v as? NSNumber, !isJSONBool(v), n.doubleValue == n.doubleValue.rounded() else {
                throw ToolError(message: "'\(k)' must be an integer")
            }
            return min(max(n.intValue, range.lowerBound), range.upperBound)
        }
        func bool(_ k: String) throws -> Bool {
            guard let v = d[k], !(v is NSNull) else { return false }
            guard let b = v as? Bool, isJSONBool(v) else { throw ToolError(message: "'\(k)' must be a boolean") }
            return b
        }
        func optBool(_ k: String) throws -> Bool? {
            guard let v = d[k], !(v is NSNull) else { return nil }
            guard let b = v as? Bool, isJSONBool(v) else { throw ToolError(message: "'\(k)' must be a boolean") }
            return b
        }
        func strings(_ k: String) throws -> [String]? {
            guard let v = d[k], !(v is NSNull) else { return nil }
            guard let a = v as? [Any] else { throw ToolError(message: "'\(k)' must be an array of strings") }
            return try a.map {
                guard let s = $0 as? String else { throw ToolError(message: "'\(k)' must be an array of strings") }
                return s.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        /// 1…`max` distinct strings, order kept.
        func ids(_ k: String, max: Int = 500) throws -> [String] {
            guard let a = try strings(k), !a.isEmpty else { throw ToolError(message: "'\(k)' must be a non-empty array of ids") }
            guard a.count <= max else { throw ToolError(message: "'\(k)' has more than \(max) ids; split it into batches") }
            var seen = Set<String>()
            return a.filter { seen.insert($0).inserted }
        }
    }

    // MARK: - Dispatch

    private func call(_ name: String, _ a: Args) async throws -> Any {
        switch name {
        case "search_books": return try await searchBooks(a)
        case "get_book": return try await getBook(a)
        case "list_authors": return try await groups { try Library.authors($0) }
        case "list_series": return try await groups { try Library.series($0) }
        case "list_tags": return try await groups { try Library.tags($0) }
        case "list_collections": return try await collections()
        case "update_books": return try await updateBooks(a)
        case "set_cover": return try await setCover(a)
        case "create_collection":
            guard let n = try a.string("name")?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty else {
                throw ToolError(message: "'name' is required")
            }
            return ["id": try await library.createCollection(named: n), "name": n]
        case "add_to_collection": return try await editCollection(a, add: true)
        default: return try await editCollection(a, add: false)
        }
    }

    // MARK: - Reading

    private func searchBooks(_ a: Args) async throws -> Any {
        var q = BookQuery(search: try a.string("query") ?? "")
        if let v = try a.string("author") { q.also.append(.author(v)) }
        if let v = try a.string("series") { q.also.append(.series(v)) }
        if let v = try a.string("tag") { q.also.append(.tag(v)) }
        if let v = try a.string("collection_id") { q.also.append(.collection(id: v)) }
        if let v = try a.string("status") {
            guard let s = ["unread": ReadingStatus.unread, "reading": .reading, "finished": .finished][v] else {
                throw ToolError(message: "'status' must be unread, reading or finished")
            }
            q.also.append(.status(s))
        }
        if let v = try a.string("format") {
            guard let f = BookFormat(rawValue: v) else { throw ToolError(message: "'format' must be epub, pdf, mobi, azw3 or cbz") }
            q.also.append(.format(f))
        }
        if let hasCover = try a.optBool("has_cover") { q.also.append(.hasCover(hasCover)) }
        if let v = try a.string("sort") {
            let sorts: [String: BookQuery.Sort] = ["title": .title, "author": .author, "dateAdded": .dateAdded,
                                                  "recentlyRead": .recentlyRead, "series": .series, "published": .published]
            guard let s = sorts[v] else { throw ToolError(message: "'sort' must be one of \(sorts.keys.sorted().joined(separator: ", "))") }
            q.sort = s
        }
        let limit = try a.int("limit", default: 25, in: 1...200), offset = try a.int("offset", default: 0, in: 0...Int.max)
        let withDescription = try a.bool("include_description")
        let query = q
        let out = try await library.pool.read { db -> Box in
            let books = try query.fetch(db, offset: offset, limit: limit)
            return Box(value: ["total": try query.count(db), "offset": offset,
                               "books": try books.map { try Self.brief(db, $0, description: withDescription) }] as Obj)
        }
        return out.value
    }

    static func status(_ progress: Double?) -> String {
        guard let p = progress, p > 0 else { return "unread" }
        return p >= 1 ? "finished" : "reading"
    }

    static func brief(_ db: Database, _ b: BookSummary, description: Bool) throws -> Obj {
        var o: Obj = ["id": b.id, "title": b.title, "authors": b.authors, "format": b.format.rawValue,
                      "has_cover": b.coverSHA != nil, "progress": b.progress ?? 0, "status": status(b.progress),
                      "tags": try String.fetchAll(db, sql: """
                        SELECT t.name FROM bookTag bt JOIN tag t ON t.id = bt.tagId WHERE bt.bookId = ? ORDER BY t.name
                        """, arguments: [b.id])]
        if let s = b.series { o["series"] = s }
        if let i = b.seriesIndex { o["series_index"] = i }
        if let r = try Int.fetchOne(db, sql: "SELECT rating FROM review WHERE bookId = ? AND deleted = 0", arguments: [b.id]), r > 0 {
            o["rating"] = r
        }
        if description, let d = try String.fetchOne(db, sql: "SELECT description FROM book WHERE id = ?", arguments: [b.id]) {
            o["description"] = d
        }
        return o
    }

    private func getBook(_ a: Args) async throws -> Any {
        guard let id = try a.string("id") else { throw ToolError(message: "'id' is required") }
        guard let m = try await library.metadata(of: id) else { throw ToolError(message: "No book with id \(id)") }
        let review = try await library.review(of: id)
        let extra = try await library.pool.read { db -> Box in
            let row = try Row.fetchOne(db, sql: """
                SELECT b.format, b.coverSHA, b.addedAt, rs.progress, rs.updatedAt, rs.finishedAt FROM book b
                LEFT JOIN readingState rs ON rs.bookId = b.id AND rs.deleted = 0 WHERE b.id = ?
                """, arguments: [id])!
            let cols = try Row.fetchAll(db, sql: """
                SELECT c.id, c.name FROM collectionBook cb JOIN collection c ON c.id = cb.collectionId
                WHERE cb.bookId = ? AND c.deleted = 0 ORDER BY c.name
                """, arguments: [id]).map { ["id": $0[0] as String, "name": $0[1] as String] }
            let iso = ISO8601DateFormatter()
            func date(_ v: Double?) -> Any { v.map { iso.string(from: Date(timeIntervalSince1970: $0)) } ?? NSNull() }
            return Box(value: ["format": row["format"] as String, "has_cover": (row["coverSHA"] as String?) != nil,
                               "collections": cols, "added": date(row["addedAt"]),
                               "progress": (row["progress"] as Double?) ?? 0, "status": Self.status(row["progress"]),
                               "last_read": date(row["updatedAt"]), "finished": date(row["finishedAt"])] as Obj)
        }
        var o = extra.value as! Obj
        o["id"] = id; o["title"] = m.title; o["tags"] = m.tags
        o["authors"] = m.authors.map { ["name": $0.name, "sort_name": $0.sortName] }
        for (k, v) in ["series": m.series, "publisher": m.publisher, "language": m.language, "published_date": m.publishedDate,
                       "isbn": m.isbn, "description": m.description] { o[k] = v ?? NSNull() }
        o["series_index"] = m.seriesIndex ?? NSNull()
        if let r = review, r.rating > 0 || !r.note.isEmpty { o["review"] = ["rating": r.rating, "note": r.note] as Obj }
        return o
    }

    private func groups(_ fetch: @escaping @Sendable (Database) throws -> [BookGroup]) async throws -> Any {
        // ponytail: the whole list, no paging; add limit/offset if a library has tens of thousands of authors.
        let rows = try await library.pool.read { db in Box(value: try fetch(db).map { ["name": $0.name, "books": $0.count] as Obj }) }
        return rows.value
    }

    private func collections() async throws -> Any {
        let rows = try await library.pool.read { db in
            Box(value: try Library.collections(db).map { ["id": $0.id, "name": $0.name, "books": $0.count] as Obj })
        }
        return rows.value
    }

    // MARK: - Writing

    private func setCover(_ a: Args) async throws -> Any {
        guard let id = try a.string("id")?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else {
            throw ToolError(message: "'id' is required")
        }
        guard var raw = try a.string("image_base64")?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            throw ToolError(message: "'image_base64' is required")
        }
        if raw.hasPrefix("data:"), let comma = raw.firstIndex(of: ",") {
            raw = String(raw[raw.index(after: comma)...])
        }
        guard let data = Data(base64Encoded: raw, options: .ignoreUnknownCharacters), !data.isEmpty else {
            throw ToolError(message: "'image_base64' is not valid base64")
        }
        guard data.count <= MetadataLookup.maxCoverBytes else {
            throw ToolError(message: "Cover image exceeds \(MetadataLookup.maxCoverBytes) bytes")
        }
        do {
            guard let sha = try await library.setCover(data, for: id) else {
                throw ToolError(message: "No book with id \(id)")
            }
            return ["id": id, "cover_sha": sha, "has_cover": true] as Obj
        } catch let e as ToolError {
            throw e
        } catch {
            throw ToolError(message: "Invalid or unsupported image data")
        }
    }

    private func updateBooks(_ a: Args) async throws -> Any {
        let ids = try a.ids("ids")
        let dry = try a.bool("dry_run")
        let add = try a.strings("add_tags") ?? [], remove = try a.strings("remove_tags") ?? []
        if add.contains("") || remove.contains("") { throw ToolError(message: "tag names must not be empty") }
        var set = Args([:])
        if let s = a.d["set"] {
            guard let o = s as? Obj else { throw ToolError(message: "'set' must be an object") }
            set = Args(o)
        }
        let edit = try Edit(set)
        if edit.isEmpty && add.isEmpty && remove.isEmpty { throw ToolError(message: "Nothing to change: give 'set', 'add_tags' or 'remove_tags'") }

        var results: [Obj] = [], unknown: [String] = []
        for id in ids {
            guard let old = try await library.metadata(of: id) else { unknown.append(id); continue }
            var new = old
            edit.apply(to: &new)
            new.tags = Array(NSOrderedSet(array: old.tags.filter { !remove.contains($0) } + add)) as! [String]
            let (before, after) = Self.changes(old, new)
            guard !after.isEmpty else { continue }
            if !dry {
                if before.keys.contains(where: { $0 != "tags" }) {
                    var m = new
                    m.tags = old.tags // tags go through removeTag / addTag below
                    try await library.updateMetadata(id, m)
                }
                for t in remove where old.tags.contains(t) && !add.contains(t) { try await library.removeTag(t, from: id) }
                for t in add where !old.tags.contains(t) { try await library.addTag(t, to: id) }
            }
            results.append(["id": id, "title": old.title, "before": before, "after": after])
        }
        return ["dry_run": dry, "changed": results.count, "unknown_ids": unknown, "books": results] as Obj
    }

    /// The `set` object of update_books, validated.
    struct Edit {
        var title: String?
        var authors: [String]?
        var series: String??, seriesIndex: Double??
        var publisher: String??, language: String??, publishedDate: String??, isbn: String??, description: String??

        var isEmpty: Bool {
            title == nil && authors == nil && series == nil && seriesIndex == nil && publisher == nil && language == nil
                && publishedDate == nil && isbn == nil && description == nil
        }

        init(_ a: Args) throws {
            let allowed: Set = ["title", "authors", "series", "series_index", "publisher", "language", "published_date", "isbn", "description"]
            if let bad = a.d.keys.first(where: { !allowed.contains($0) }) { throw ToolError(message: "Unknown field '\(bad)' in 'set'") }
            if a.has("title") {
                guard let t = try a.string("title")?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else {
                    throw ToolError(message: "'title' must be a non-empty string")
                }
                title = t
            }
            if a.has("authors") {
                guard let list = try a.strings("authors"), !list.contains("") else { throw ToolError(message: "'authors' must be non-empty names") }
                authors = list
            }
            // null clears; "" clears too.
            func opt(_ k: String) throws -> String?? {
                guard a.has(k) else { return nil }
                let s = try a.string(k)?.trimmingCharacters(in: .whitespacesAndNewlines)
                return .some(s?.isEmpty == true ? nil : s)
            }
            series = try opt("series"); publisher = try opt("publisher"); language = try opt("language")
            publishedDate = try opt("published_date"); isbn = try opt("isbn"); description = try opt("description")
            if let v = a.d["series_index"] {
                if v is NSNull { seriesIndex = .some(nil) }
                else if let n = v as? NSNumber, !isJSONBool(v), n.doubleValue.isFinite { seriesIndex = .some(n.doubleValue) }
                else { throw ToolError(message: "'series_index' must be a number or null") }
            }
            // Removing a book from its series also drops its volume number, unless one is given.
            if case .some(.none) = series, seriesIndex == nil { seriesIndex = .some(nil) }
        }

        func apply(to m: inout BookMetadata) {
            if let title { m.title = title }
            // A name already on the book keeps its sort name; new names get the default one.
            if let authors { let old = m.authors; m.authors = authors.map { n in old.first { $0.name == n } ?? Person(name: n) } }
            if let series { m.series = series }
            if let seriesIndex { m.seriesIndex = seriesIndex }
            if let publisher { m.publisher = publisher }
            if let language { m.language = language }
            if let publishedDate { m.publishedDate = publishedDate }
            if let isbn { m.isbn = isbn }
            if let description { m.description = description }
        }
    }

    /// Only the fields that differ, as (before, after) JSON objects (a cleared field shows as null).
    static func changes(_ a: BookMetadata, _ b: BookMetadata) -> (Obj, Obj) {
        var before = Obj(), after = Obj()
        func diff<T: Equatable>(_ k: String, _ x: T, _ y: T, _ j: (T) -> Any) {
            if x != y { before[k] = j(x); after[k] = j(y) }
        }
        diff("title", a.title, b.title) { $0 }
        diff("authors", a.authors.map(\.name), b.authors.map(\.name)) { $0 }
        diff("series", a.series, b.series) { $0 ?? NSNull() }
        diff("series_index", a.seriesIndex, b.seriesIndex) { $0 ?? NSNull() }
        diff("publisher", a.publisher, b.publisher) { $0 ?? NSNull() }
        diff("language", a.language, b.language) { $0 ?? NSNull() }
        diff("published_date", a.publishedDate, b.publishedDate) { $0 ?? NSNull() }
        diff("isbn", a.isbn, b.isbn) { $0 ?? NSNull() }
        diff("description", a.description, b.description) { $0 ?? NSNull() }
        diff("tags", a.tags.sorted(), b.tags.sorted()) { $0 }
        return (before, after)
    }

    private func editCollection(_ a: Args, add: Bool) async throws -> Any {
        guard let cid = try a.string("collection_id") else { throw ToolError(message: "'collection_id' is required") }
        let ids = try a.ids("book_ids")
        let (known, live) = try await library.pool.read { db -> (Set<String>, Bool) in
            let marks = databaseQuestionMarks(count: ids.count)
            return (Set(try String.fetchAll(db, sql: "SELECT id FROM book WHERE deleted = 0 AND id IN (\(marks))", arguments: StatementArguments(ids))),
                    try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM collection WHERE id = ? AND deleted = 0)", arguments: [cid]) ?? false)
        }
        guard live else { throw ToolError(message: "No collection with id \(cid); use list_collections or create_collection") }
        for id in ids where known.contains(id) {
            if add { try await library.addBook(id, toCollection: cid) } else { try await library.removeBook(id, fromCollection: cid) }
        }
        return [add ? "added" : "removed": known.count, "unknown_ids": ids.filter { !known.contains($0) }] as Obj
    }
}

/// `v is Bool` is also true for an NSNumber 0 or 1 parsed from JSON, so check the CFBoolean type instead.
func isJSONBool(_ v: Any) -> Bool {
    (v as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() } ?? false
}
