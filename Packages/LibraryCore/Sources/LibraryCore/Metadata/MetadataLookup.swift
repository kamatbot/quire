// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import GRDB

public struct MetadataCandidate: Sendable, Hashable {
    public enum Source: String, Sendable {
        case appleBooks, openLibrary, googleBooks, hardcover
        case wikidata, inventaire, crossref, bookBrainz, isfdb, openBD, dnb, bnf
    }

    public var title: String
    public var authors: [String] = []
    public var publisher: String?
    public var publishedDate: String?
    public var description: String?
    public var isbn: String?
    public var subjects: [String] = []
    public var coverURL: URL?
    public var series: String?
    public var seriesIndex: Double?
    public var language: String?
    public var source: Source
}

/// Concurrent book metadata lookup across free keyless sources (Apple Books, Open Library, Google Books,
/// Inventaire, Wikidata, Crossref, ISFDB, BookBrainz, and language/ISBN-gated OpenBD, DNB, BnF) plus optional Hardcover.
/// Responses are untrusted.
// ponytail: keyless Google Books shares one public daily quota and often answers 429; add an API key (or a Worker proxy
// holding one) if the free keyless sources aren't enough.
public enum MetadataLookup {
    static let maxResponseBytes = 4 << 20
    static let maxCoverBytes = 15 << 20
    static let userAgent = "Quire/1.0 (https://github.com/kamatbot/quire)"

    struct OpenLibraryHit: Sendable {
        var candidate: MetadataCandidate
        var workKey: String?
        var editionKey: String?
        var descriptionIsSnippet: Bool = false

        var workID: String? {
            guard let workKey, workKey.hasPrefix("/works/") else { return nil }
            let id = String(workKey.dropFirst(7))
            return id.wholeMatch(of: /OL\d+W/) != nil ? id : nil
        }
    }

    struct InventaireHit: Sendable {
        var candidate: MetadataCandidate
        var wikidataID: String?
        var olWorkID: String?
    }

    struct WikidataHit: Sendable {
        var candidate: MetadataCandidate
        var qID: String
        var olWorkID: String?
    }

    struct CandidateEntry: Sendable {
        var candidate: MetadataCandidate
        var olWorkID: String?
        var wikidataID: String?
        var descriptionIsSnippet: Bool = false
    }

    /// ISBN lookup first; falls back to title/author when the ISBN finds nothing. Never throws: a failing source yields no results.
    /// `language` (the book's, e.g. "de" or "en-US") makes Open Library answer with that language's edition and enables regional catalogs.
    public static func search(title: String? = nil, author: String? = nil, isbn: String? = nil, language: String? = nil,
                              hardcoverToken: String? = nil, session: URLSession = .shared) async -> [MetadataCandidate] {
        let lang = language.map { String($0.prefix { $0.isLetter }).lowercased() }.flatMap { $0.count == 2 ? $0 : nil }
        let token = hardcoverToken.map(Self.hardcoverToken).flatMap { $0.isEmpty ? nil : $0 }
        if let isbn = isbn?.filter({ $0.isNumber || $0 == "X" || $0 == "x" }).uppercased(), !isbn.isEmpty {
            let hits = await query(ol: [("isbn", isbn)], google: "isbn:\(isbn)", apple: isbn, hardcover: isbn, isbn: isbn,
                                   lang: lang, token: token, session: session)
            if !hits.isEmpty { return hits }
        }
        let author = author.flatMap { $0.isEmpty ? nil : $0 }
        // Store titles carry series/marketing suffixes the catalogues don't: try the cleaned title, then its subtitle.
        let titles = title.map(searchTitles) ?? []
        for t in titles.isEmpty ? [nil] : titles.map(Optional.some) {
            var ol: [(String, String)] = []
            var google: [String] = []
            if let t { ol.append(("title", t)); google.append("intitle:\(t)") }
            if let author { ol.append(("author", author)); google.append("inauthor:\(author)") }
            guard !ol.isEmpty else { return [] }
            let apple = [t, author].compactMap { $0 }.joined(separator: " ")
            let hits = await query(ol: ol, google: google.joined(separator: " "), apple: apple, hardcover: apple, isbn: nil,
                                   lang: lang, token: token, title: t, author: author, session: session)
            if !hits.isEmpty { return hits }
        }
        return []
    }

    /// "The Raven Scholar (Eternal Path Trilogy)" → ["The Raven Scholar"];
    /// "Bladeborn Saga 0003: An Echo of Titans" → ["Bladeborn Saga 0003", "An Echo of Titans"].
    static func searchTitles(_ title: String) -> [String] {
        let bare = title.replacing(/\s*[\(\[][^\)\]]*[\)\]]/, with: "")
        let parts = bare.split(separator: ":").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return Array(parts.prefix(2))
    }

    private static func query(ol: [(String, String)], google: String, apple: String, hardcover: String, isbn: String?,
                              lang: String?, token: String?, title: String? = nil, author: String? = nil,
                              session: URLSession) async -> [MetadataCandidate] {
        var olURL = URLComponents(string: "https://openlibrary.org/search.json")!
        // `key` is required for Open Library to fill `editions` (the edition the query matched).
        olURL.queryItems = ol.map { URLQueryItem(name: $0.0, value: $0.1) } + [
            URLQueryItem(name: "fields", value: "key,title,author_name,publisher,first_publish_year,isbn,subject,cover_i,first_sentence,"
                + "editions,editions.key,editions.title,editions.language,editions.isbn,editions.cover_i,editions.publisher,editions.publish_date"),
            URLQueryItem(name: "limit", value: "10"),
        ] + (lang.map { [URLQueryItem(name: "lang", value: $0)] } ?? [])
        let byISBN = ol.first?.0 == "isbn"
        var gURL = URLComponents(string: "https://www.googleapis.com/books/v1/volumes")!
        gURL.queryItems = [URLQueryItem(name: "q", value: google), URLQueryItem(name: "maxResults", value: "10")]

        async let a: [OpenLibraryHit] = {
            guard let json = await fetchJSON(olURL.url!, session: session) else { return [] }
            let parsed = parseOpenLibraryHits(json, byISBN: byISBN)
            return await enrichOpenLibrary(parsed, session: session)
        }()
        async let b = fetchJSON(gURL.url!, session: session).map(parseGoogle) ?? []
        async let c = appleSearch(apple, isbn: isbn, title: title, author: author, session: session)
        async let h = token == nil ? [] : hardcoverSearch(hardcover, token: token!, session: session)
        async let inv = inventaireSearch(isbn: isbn, title: title, author: author, lang: lang, session: session)
        async let cr = crossrefSearch(isbn: isbn, title: title, author: author, session: session)
        async let isf = isbn == nil ? [] : isfdbSearch(isbn: isbn!, session: session)
        async let bb = isbn == nil ? bookBrainzSearch(title: title, author: author, session: session) : []
        async let obd = (shouldQueryOpenBD(isbn: isbn, lang: lang) && isbn != nil) ? openBDSearch(isbn: isbn!, session: session) : []
        async let dnb = shouldQueryDNB(isbn: isbn, lang: lang) ? dnbSearch(isbn: isbn, title: title, author: author, session: session) : []
        async let bnf = shouldQueryBnF(isbn: isbn, lang: lang) ? bnfSearch(isbn: isbn, title: title, author: author, session: session) : []

        let (olHits, googleHits, appleHits, hardcoverHits, invHits, crHits, isfdbHits, bbHits, openBDHits, dnbHits, bnfHits) =
            await (a, b, c, h, inv, cr, isf, bb, obd, dnb, bnf)

        let olWorkIDs = uniqueStrings(olHits.compactMap(\.workID), limit: 5)
        let qIDs = uniqueStrings(invHits.compactMap(\.wikidataID), limit: 5)
        let wdHits = await wikidataEnrich(workIDs: olWorkIDs, qIDs: qIDs, title: title, author: author, lang: lang, session: session)

        var entries: [CandidateEntry] = []
        entries += hardcoverHits.map { CandidateEntry(candidate: $0) }
        entries += appleHits.map { CandidateEntry(candidate: $0) }
        entries += olHits.map { CandidateEntry(candidate: $0.candidate, olWorkID: $0.workID, descriptionIsSnippet: $0.descriptionIsSnippet) }
        entries += googleHits.map { CandidateEntry(candidate: $0) }
        entries += invHits.map { CandidateEntry(candidate: $0.candidate, olWorkID: $0.olWorkID, wikidataID: $0.wikidataID) }
        entries += crHits.map { CandidateEntry(candidate: $0) }
        entries += isfdbHits.map { CandidateEntry(candidate: $0) }
        entries += openBDHits.map { CandidateEntry(candidate: $0) }
        entries += dnbHits.map { CandidateEntry(candidate: $0) }
        entries += bnfHits.map { CandidateEntry(candidate: $0) }
        entries += bbHits.map { CandidateEntry(candidate: $0) }

        entries = mergeByISBN(entries)
        entries = applyWikidata(wdHits, to: entries)
        return enrichMatches(entries.map(\.candidate))
    }

    private static func uniqueStrings(_ items: [String], limit: Int) -> [String] {
        var seen: Set<String> = []
        var out: [String] = []
        for item in items where seen.insert(item).inserted {
            out.append(item)
            if out.count == limit { break }
        }
        return out
    }

    static func withSeries(_ list: [MetadataCandidate]) -> [MetadataCandidate] {
        enrichMatches(list)
    }

    static func titleAuthorKey(_ c: MetadataCandidate) -> String {
        let surname = c.authors.first?.split(separator: " ").last.map(String.init) ?? ""
        return (c.title + "|" + surname).lowercased().filter { $0.isLetter || $0.isNumber || $0 == "|" }
    }

    /// Collapse same-ISBN candidates into one richer record, preserving the earlier source and order.
    static func mergeByISBN(_ entries: [CandidateEntry]) -> [CandidateEntry] {
        var out: [CandidateEntry] = []
        for entry in entries {
            if let isbn = entry.candidate.isbn.flatMap(cleanISBN),
               let i = out.firstIndex(where: { $0.candidate.isbn.flatMap(cleanISBN) == isbn }) {
                var target = out[i]
                mergeCandidate(&target.candidate, from: entry.candidate,
                               targetSnippet: &target.descriptionIsSnippet, sourceSnippet: entry.descriptionIsSnippet)
                target.olWorkID = target.olWorkID ?? entry.olWorkID
                target.wikidataID = target.wikidataID ?? entry.wikidataID
                out[i] = target
            } else {
                out.append(entry)
            }
        }
        return out
    }

    /// Fold Wikidata works into matching candidates (by Q-ID, OL work ID, ISBN, or title+surname); append unmatched hits.
    static func applyWikidata(_ wdHits: [WikidataHit], to entries: [CandidateEntry]) -> [CandidateEntry] {
        var out = entries
        for wd in wdHits {
            let wdISBN = wd.candidate.isbn.flatMap(cleanISBN)
            let wdKey = titleAuthorKey(wd.candidate)
            var matched = false
            for i in out.indices {
                let sameQ = out[i].wikidataID == wd.qID
                let sameOL = out[i].olWorkID != nil && out[i].olWorkID == wd.olWorkID
                let sameISBN = wdISBN != nil && out[i].candidate.isbn.flatMap(cleanISBN) == wdISBN
                let sameTitle = !wdKey.hasPrefix("|") && !wdKey.hasSuffix("|") && titleAuthorKey(out[i].candidate) == wdKey
                if sameQ || sameOL || sameISBN || sameTitle {
                    matched = true
                    var target = out[i]
                    mergeCandidate(&target.candidate, from: wd.candidate, targetSnippet: &target.descriptionIsSnippet, sourceSnippet: false)
                    target.wikidataID = target.wikidataID ?? wd.qID
                    target.olWorkID = target.olWorkID ?? wd.olWorkID
                    out[i] = target
                }
            }
            if !matched {
                out.append(CandidateEntry(candidate: wd.candidate, olWorkID: wd.olWorkID, wikidataID: wd.qID))
            }
        }
        return out
    }

    /// Propagate missing fields across candidates matching by title + author surname. ISBN is edition-specific, so it never
    /// crosses over; author-less candidates are left alone (a bare title is too weak a match).
    static func enrichMatches(_ list: [MetadataCandidate]) -> [MetadataCandidate] {
        var donors: [String: MetadataCandidate] = [:]
        for var c in list where !c.authors.isEmpty {
            // Catalog series are per edition and mostly publisher imprints ("Diogenes Taschenbuch"); keep them on their own row.
            if [.openLibrary, .dnb, .bnf].contains(c.source) { c.series = nil; c.seriesIndex = nil }
            let k = titleAuthorKey(c)
            if var existing = donors[k] {
                var dummyA = false
                mergeCandidate(&existing, from: c, targetSnippet: &dummyA, sourceSnippet: false)
                donors[k] = existing
            } else {
                donors[k] = c
            }
        }
        return list.map { c in
            guard !c.authors.isEmpty, let donor = donors[titleAuthorKey(c)] else { return c }
            var merged = c
            var dummy = false
            mergeCandidate(&merged, from: donor, targetSnippet: &dummy, sourceSnippet: false)
            merged.isbn = c.isbn
            return merged
        }
    }

    private static func mergeCandidate(_ dst: inout MetadataCandidate, from src: MetadataCandidate,
                                       targetSnippet: inout Bool, sourceSnippet: Bool) {
        if dst.description == nil || (targetSnippet && !sourceSnippet && src.description != nil) {
            dst.description = src.description
            targetSnippet = sourceSnippet
        }
        dst.publisher = dst.publisher ?? src.publisher
        dst.publishedDate = dst.publishedDate ?? src.publishedDate
        dst.isbn = dst.isbn ?? src.isbn
        dst.coverURL = dst.coverURL ?? src.coverURL
        dst.language = dst.language ?? src.language
        if dst.authors.isEmpty { dst.authors = src.authors }
        if dst.series == nil, let s = src.series {
            dst.series = s
            dst.seriesIndex = src.seriesIndex
        } else if dst.seriesIndex == nil, let ds = dst.series, let ss = src.series,
                  SeriesParser.key(ds) == SeriesParser.key(ss) {
            dst.seriesIndex = src.seriesIndex
        }
        for s in src.subjects where dst.subjects.count < 20 {
            if !dst.subjects.contains(where: { $0.caseInsensitiveCompare(s) == .orderedSame }) {
                dst.subjects.append(s)
            }
        }
    }

    // MARK: Hardcover (GraphQL, the person's own API token from hardcover.app/account/api)

    static let hardcoverURL = URL(string: "https://api.hardcover.app/v1/graphql")!

    /// Tokens are often pasted with the "Bearer " prefix Hardcover's page shows.
    static func hardcoverToken(_ raw: String) -> String {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.lowercased().hasPrefix("bearer ") ? String(t.dropFirst(7)).trimmingCharacters(in: .whitespaces) : t
    }

    static func hardcoverSearch(_ q: String, token: String, session: URLSession) async -> [MetadataCandidate] {
        let gql = "query Search($q: String!) { search(query: $q, query_type: \"Book\", per_page: 10, page: 1) { results } }"
        guard let json = await hardcover(gql, variables: ["q": q], token: token, session: session) else { return [] }
        return parseHardcover(json)
    }

    /// The account's username when the token works, nil otherwise.
    public static func hardcoverUser(token: String, session: URLSession = .shared) async -> String? {
        let json = await hardcover("{ me { username } }", variables: [:], token: hardcoverToken(token), session: session)
        let me = (json?["data"] as? [String: Any])?["me"]
        return ((me as? [[String: Any]])?.first ?? me as? [String: Any])?["username"] as? String
    }

    static func hardcover(_ query: String, variables: [String: String], token: String, session: URLSession) async -> [String: Any]? {
        var request = URLRequest(url: hardcoverURL, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("Quire", forHTTPHeaderField: "User-Agent")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["query": query, "variables": variables])
        guard let data = try? await fetch(request, cap: maxResponseBytes, session: session) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func parseHardcover(_ json: [String: Any]) -> [MetadataCandidate] {
        let results = ((json["data"] as? [String: Any])?["search"] as? [String: Any])?["results"]
        let hits = (results as? [String: Any])?["hits"] as? [Any] ?? results as? [Any] ?? []
        return hits.compactMap { hit in
            guard let hit = hit as? [String: Any] else { return nil }
            let d = hit["document"] as? [String: Any] ?? hit
            guard let title = d["title"] as? String, !title.isEmpty else { return nil }
            let featured = d["featured_series"] as? [String: Any]
            let isbns = d["isbns"] as? [String] ?? []
            let cover = ((d["image"] as? [String: Any])?["url"] as? String).flatMap(URL.init(string:))
            return MetadataCandidate(
                title: title,
                authors: (d["author_names"] as? [String] ?? []).map { $0.split(separator: " ").joined(separator: " ") },
                publishedDate: (d["release_year"] as? Int).map(String.init),
                description: d["description"] as? String,
                isbn: isbns.first { $0.count == 13 } ?? isbns.first,
                subjects: Array((d["genres"] as? [String] ?? []).prefix(10)),
                coverURL: cover?.scheme == "https" ? cover : nil,
                series: (featured?["series"] as? [String: Any])?["name"] as? String,
                seriesIndex: (featured?["position"] as? NSNumber)?.doubleValue,
                source: .hardcover)
        }
    }

    // MARK: Apple Books

    static func appleSearch(_ term: String, isbn: String?, title: String?, author: String?,
                            session: URLSession) async -> [MetadataCandidate] {
        if let isbn {
            var lookupURL = URLComponents(string: "https://itunes.apple.com/lookup")!
            lookupURL.queryItems = [URLQueryItem(name: "isbn", value: isbn)]
            if let json = await fetchJSON(lookupURL.url!, timeout: 8, session: session) {
                let hits = parseApple(json, title: nil, author: nil, isbn: isbn)
                if !hits.isEmpty { return hits }
            }
        }
        guard !term.isEmpty else { return [] }
        var aURL = URLComponents(string: "https://itunes.apple.com/search")!
        aURL.queryItems = [URLQueryItem(name: "term", value: term), URLQueryItem(name: "entity", value: "ebook"),
                           URLQueryItem(name: "limit", value: "10")]
        return await fetchJSON(aURL.url!, timeout: 8, session: session)
            .map { parseApple($0, title: title, author: author, isbn: isbn) } ?? []
    }

    /// Apple's search is free-text and loose, so keep only results by the author we asked for (matched on surname)
    /// whose title shares a real word (4+ letters) with ours.
    static func parseApple(_ json: [String: Any], title wanted: String?, author: String?,
                           isbn: String? = nil) -> [MetadataCandidate] {
        let surname = author?.split(separator: " ").last.map { $0.lowercased() }
        let words = (wanted ?? "").lowercased().split { !$0.isLetter && !$0.isNumber }.filter { $0.count >= 4 }
        return (json["results"] as? [Any] ?? []).compactMap { r in
            guard let r = r as? [String: Any],
                  r["wrapperType"] as? String != "audiobook",
                  let rawTitle = r["trackName"] as? String, !rawTitle.isEmpty else { return nil }
            let artist = r["artistName"] as? String ?? ""
            if let surname, !artist.lowercased().contains(surname) { return nil }
            if !words.isEmpty, !words.contains(where: { rawTitle.lowercased().contains($0) }) { return nil }
            var title = rawTitle
            var series: String?
            var seriesIndex: Double?
            if let match = SeriesParser.parse(rawTitle) {
                title = match.title
                series = match.series
                seriesIndex = match.index
            } else if let col = (r["collectionName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !col.isEmpty, col.caseInsensitiveCompare(rawTitle) != .orderedSame {
                // A collection without a volume number is usually a store bundle or imprint, not a series.
                let parsed = parseSeriesString(col)
                if parsed.1 != nil { (series, seriesIndex) = parsed }
            }
            let art = (r["artworkUrl100"] as? String)?.replacingOccurrences(of: "100x100bb", with: "1000x1000bb")
            return MetadataCandidate(
                title: title,
                authors: artist.isEmpty ? [] : artist.components(separatedBy: " & "),
                publishedDate: (r["releaseDate"] as? String).map { String($0.prefix(10)) },
                description: (r["description"] as? String).map(plainText),
                isbn: isbn,
                subjects: (r["genres"] as? [String] ?? []).filter { $0 != "Books" },
                coverURL: art.flatMap(URL.init(string:)).flatMap { $0.scheme == "https" ? $0 : nil },
                series: series,
                seriesIndex: seriesIndex,
                source: .appleBooks)
        }
    }

    /// Apple descriptions are light HTML: keep paragraph breaks, drop tags, decode the common entities.
    static func plainText(_ html: String) -> String {
        EPUB.plainText(utf8: Array(html.utf8), epub: false)
    }

    /// Same ISBN from both sources → one candidate, Open Library first, gaps filled from Google.
    static func merge(_ a: [MetadataCandidate], _ b: [MetadataCandidate]) -> [MetadataCandidate] {
        mergeByISBN((a + b).map { CandidateEntry(candidate: $0) }).map(\.candidate)
    }

    // MARK: Open Library

    static func parseOpenLibrary(_ json: [String: Any], byISBN: Bool = false) -> [MetadataCandidate] {
        parseOpenLibraryHits(json, byISBN: byISBN).map(\.candidate)
    }

    /// A doc is a work; `editions.docs[0]` is the edition the query matched (by ISBN, or in the `lang` asked for).
    /// That edition's ISBN, cover and publisher win; its title wins for an ISBN match or a non-English edition,
    /// so a Spanish ISBN gives "El imperio final", not the work's "The Final Empire".
    static func parseOpenLibraryHits(_ json: [String: Any], byISBN: Bool = false) -> [OpenLibraryHit] {
        (json["docs"] as? [Any] ?? []).compactMap { d in
            guard let d = d as? [String: Any], var title = d["title"] as? String, !title.isEmpty else { return nil }
            let ed = ((d["editions"] as? [String: Any])?["docs"] as? [Any])?.first as? [String: Any] ?? [:]
            let edLangs = ed["language"] as? [String]
            if let t = ed["title"] as? String, !t.isEmpty,
               byISBN || edLangs.map({ !$0.isEmpty && !$0.contains("eng") }) == true { title = t }
            let isbns = (ed["isbn"] as? [String] ?? []) + (d["isbn"] as? [String] ?? [])
            let cover = ed["cover_i"] as? Int ?? d["cover_i"] as? Int
            let firstSentence = (d["first_sentence"] as? [String])?.first
            let candidate = MetadataCandidate(
                title: title,
                authors: d["author_name"] as? [String] ?? [],
                publisher: (ed["publisher"] as? [String])?.first ?? (d["publisher"] as? [String])?.first,
                publishedDate: (ed["publish_date"] as? [String])?.first ?? (d["first_publish_year"] as? Int).map(String.init),
                description: firstSentence,
                isbn: isbns.first { $0.count == 13 } ?? isbns.first,
                subjects: Array((d["subject"] as? [String] ?? []).prefix(20)),
                coverURL: cover.flatMap { URL(string: "https://covers.openlibrary.org/b/id/\($0)-L.jpg") },
                language: edLangs?.first.flatMap(iso2Language),
                source: .openLibrary)
            return OpenLibraryHit(
                candidate: candidate,
                workKey: d["key"] as? String,
                editionKey: ed["key"] as? String,
                descriptionIsSnippet: firstSentence != nil)
        }
    }

    private struct OLWorkEnrichment: Sendable {
        var resolvedWorkKey: String?
        var description: String?
        var subjects: [String] = []
    }

    private struct OLEditionEnrichment: Sendable {
        var series: String?
        var seriesIndex: Double?
        var publisher: String?
        var publishedDate: String?
        var isbn: String?
        var coverURL: URL?
        var language: String?
    }

    /// Follow up top 3 Open Library hits with `/works/{id}.json` (real description, subjects) and `/books/{id}.json` (series, edition fields).
    static func enrichOpenLibrary(_ hits: [OpenLibraryHit], session: URLSession) async -> [OpenLibraryHit] {
        let limit = min(3, hits.count)
        guard limit > 0 else { return hits }
        var out = hits
        await withTaskGroup(of: (Int, OLWorkEnrichment?, OLEditionEnrichment?).self) { group in
            for i in 0..<limit {
                let workKey = hits[i].workKey
                let editionKey = hits[i].editionKey
                guard (workKey?.hasPrefix("/works/") == true) || (editionKey?.hasPrefix("/books/") == true) else { continue }
                group.addTask {
                    async let w = fetchOLWork(workKey, session: session)
                    async let e = fetchOLEdition(editionKey, session: session)
                    return await (i, w, e)
                }
            }
            for await (i, w, e) in group {
                if let w {
                    if let resolved = w.resolvedWorkKey { out[i].workKey = resolved }
                    if let desc = w.description, !desc.isEmpty {
                        out[i].candidate.description = desc
                        out[i].descriptionIsSnippet = false
                    }
                    for s in w.subjects where out[i].candidate.subjects.count < 20 {
                        if !out[i].candidate.subjects.contains(where: { $0.caseInsensitiveCompare(s) == .orderedSame }) {
                            out[i].candidate.subjects.append(s)
                        }
                    }
                }
                if let e {
                    if out[i].candidate.series == nil, let s = e.series {
                        out[i].candidate.series = s
                        out[i].candidate.seriesIndex = e.seriesIndex
                    }
                    out[i].candidate.publisher = out[i].candidate.publisher ?? e.publisher
                    out[i].candidate.publishedDate = out[i].candidate.publishedDate ?? e.publishedDate
                    out[i].candidate.isbn = out[i].candidate.isbn ?? e.isbn
                    out[i].candidate.coverURL = out[i].candidate.coverURL ?? e.coverURL
                    out[i].candidate.language = out[i].candidate.language ?? e.language
                }
            }
        }
        return out
    }

    private static func fetchOLWork(_ key: String?, session: URLSession) async -> OLWorkEnrichment? {
        guard let key, key.hasPrefix("/works/"),
              let url = URL(string: "https://openlibrary.org\(key).json"),
              var json = await fetchJSON(url, timeout: 8, session: session) else { return nil }
        var resolvedKey: String?
        if (json["type"] as? [String: Any])?["key"] as? String == "/type/redirect",
           let loc = json["location"] as? String, loc.hasPrefix("/works/"),
           let redirectURL = URL(string: "https://openlibrary.org\(loc).json"),
           let target = await fetchJSON(redirectURL, timeout: 8, session: session) {
            json = target
            resolvedKey = loc
        }
        let rawDesc = (json["description"] as? String) ?? ((json["description"] as? [String: Any])?["value"] as? String)
        let desc = rawDesc?.trimmingCharacters(in: .whitespacesAndNewlines)
        let subjects = (json["subjects"] as? [String] ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        return OLWorkEnrichment(resolvedWorkKey: resolvedKey, description: desc?.isEmpty == true ? nil : desc, subjects: Array(subjects.prefix(20)))
    }

    private static func fetchOLEdition(_ key: String?, session: URLSession) async -> OLEditionEnrichment? {
        guard let key, key.hasPrefix("/books/"),
              let url = URL(string: "https://openlibrary.org\(key).json"),
              let json = await fetchJSON(url, timeout: 8, session: session) else { return nil }
        let rawSeries = (json["series"] as? [String])?.first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        let parsedSeries = rawSeries.map(parseSeriesString)
        let isbns = ((json["isbn_13"] as? [String] ?? []) + (json["isbn_10"] as? [String] ?? [])).compactMap(cleanISBN)
        let coverID = (json["covers"] as? [Int])?.first { $0 > 0 }
        let langKey = ((json["languages"] as? [[String: Any]])?.first?["key"] as? String)?.split(separator: "/").last.map(String.init)
        return OLEditionEnrichment(
            series: parsedSeries?.0,
            seriesIndex: parsedSeries?.1,
            publisher: (json["publishers"] as? [String])?.first,
            publishedDate: json["publish_date"] as? String,
            isbn: isbns.first { $0.count == 13 } ?? isbns.first,
            coverURL: coverID.flatMap { URL(string: "https://covers.openlibrary.org/b/id/\($0)-L.jpg") },
            language: langKey.flatMap(iso2Language))
    }

    // MARK: Google Books

    static func parseGoogle(_ json: [String: Any]) -> [MetadataCandidate] {
        (json["items"] as? [Any] ?? []).compactMap { item in
            guard let v = (item as? [String: Any])?["volumeInfo"] as? [String: Any], let title = v["title"] as? String, !title.isEmpty else { return nil }
            let ids = v["industryIdentifiers"] as? [[String: Any]] ?? []
            let isbn = ids.first { $0["type"] as? String == "ISBN_13" }?["identifier"] as? String
                ?? ids.first { $0["type"] as? String == "ISBN_10" }?["identifier"] as? String
            let thumb = ((v["imageLinks"] as? [String: Any])?["thumbnail"] as? String)?
                .replacingOccurrences(of: "http://", with: "https://")
            return MetadataCandidate(
                title: [title, v["subtitle"] as? String].compactMap { $0 }.joined(separator: ": "),
                authors: v["authors"] as? [String] ?? [],
                publisher: v["publisher"] as? String,
                publishedDate: v["publishedDate"] as? String,
                description: v["description"] as? String,
                isbn: isbn,
                subjects: v["categories"] as? [String] ?? [],
                coverURL: thumb.flatMap(URL.init(string:)),
                language: (v["language"] as? String).flatMap(iso2Language),
                source: .googleBooks)
        }
    }

    // MARK: HTTP Helpers

    static func fetchJSON(_ url: URL, accept: String = "application/json", timeout: TimeInterval = 15,
                          session: URLSession) async -> [String: Any]? {
        (await fetchJSONValue(url, accept: accept, timeout: timeout, session: session)) as? [String: Any]
    }

    static func fetchJSONValue(_ url: URL, accept: String = "application/json", timeout: TimeInterval = 15,
                               session: URLSession) async -> Any? {
        guard let data = try? await fetch(url, cap: maxResponseBytes, accept: accept, timeout: timeout, session: session) else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }

    static func fetchXML(_ url: URL, timeout: TimeInterval = 8, session: URLSession) async -> Data? {
        try? await fetch(url, cap: maxResponseBytes, accept: "application/xml", timeout: timeout, session: session)
    }

    /// GET with a hard byte cap, enforced while streaming.
    static func fetch(_ url: URL, cap: Int, accept: String = "application/json", timeout: TimeInterval = 15,
                      session: URLSession) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.setValue(accept, forHTTPHeaderField: "Accept")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        return try await fetch(request, cap: cap, session: session)
    }

    static func fetch(_ request: URLRequest, cap: Int, session: URLSession) async throws -> Data {
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        if http.expectedContentLength > cap { throw URLError(.dataLengthExceedsMaximum) }
        var data = Data()
        for try await byte in bytes {
            data.append(byte)
            if data.count > cap { throw URLError(.dataLengthExceedsMaximum) }
        }
        return data
    }
}

extension Library {
    /// Writes a chosen candidate onto a book: fields it has overwrite, missing ones are kept (series and its number together).
    /// Downloads and thumbnails its cover (https only). Subjects are added as tags (first 10).
    public func applyMetadata(_ c: MetadataCandidate, to bookId: String, session: URLSession = .shared) async throws {
        guard var m = try await metadata(of: bookId) else { return }
        m.title = c.title
        if !c.authors.isEmpty { m.authors = c.authors.map { Person(name: $0) } }
        m.publisher = c.publisher ?? m.publisher
        m.publishedDate = c.publishedDate ?? m.publishedDate
        m.description = c.description ?? m.description
        m.isbn = c.isbn ?? m.isbn
        m.language = m.language ?? c.language
        if let s = c.series { m.series = s; m.seriesIndex = c.seriesIndex }
        for s in c.subjects.prefix(10) where !m.tags.contains(where: { $0.caseInsensitiveCompare(s) == .orderedSame }) {
            m.tags.append(s)
        }

        var coverSHA: String?
        if let url = c.coverURL, url.scheme == "https" {
            let data = try await MetadataLookup.fetch(url, cap: MetadataLookup.maxCoverBytes, session: session)
            coverSHA = try writeThumbnails(data)
        }
        try await pool.write { [m, coverSHA] db in try self.writeMetadata(db, bookId, m, coverSHA: coverSHA) }
    }
}
