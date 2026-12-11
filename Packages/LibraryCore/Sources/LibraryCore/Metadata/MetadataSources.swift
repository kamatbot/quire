// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation

// Free keyless metadata providers: Inventaire, Wikidata, Crossref, ISFDB, BookBrainz,
// plus language/ISBN-gated OpenBD (ja), DNB (de), and BnF (fr).
// Library of Congress is intentionally excluded: lx2.loc.gov:210 fails TLS (blocked by ATS),
// www.loc.gov/?fo=json returns HTTP 403 WAF, and id.loc.gov/resources/instances/suggest2 returns 0 ISBN hits.
extension MetadataLookup {

    // MARK: Shared Helpers

    static func cleanISBN(_ raw: String) -> String? {
        let s = raw.filter { $0.isNumber || $0 == "X" || $0 == "x" }.uppercased()
        return (s.count == 10 || s.count == 13) ? s : nil
    }

    static func iso2Language(_ raw: String) -> String? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let map = [
            "eng": "en", "ger": "de", "deu": "de", "fre": "fr", "fra": "fr",
            "spa": "es", "jpn": "ja", "ita": "it", "por": "pt", "rus": "ru",
            "zho": "zh", "chi": "zh", "kor": "ko", "dut": "nl", "nld": "nl",
            "pol": "pl", "swe": "sv", "nor": "no", "dan": "da", "fin": "fi",
            "heb": "he", "ara": "ar", "tur": "tr", "hun": "hu", "cze": "cs",
            "ces": "cs", "gre": "el", "ell": "el",
        ]
        if let mapped = map[s] { return mapped }
        if s.count == 2, s.allSatisfy({ $0.isASCII && $0.isLetter }) { return s }
        return nil
    }

    static func isbnCountryMatches(_ isbn: String?, prefixes13: [String], prefixes10: [String]) -> Bool {
        guard let clean = isbn.flatMap(cleanISBN) else { return false }
        if clean.count == 13 { return prefixes13.contains { clean.hasPrefix($0) } }
        return prefixes10.contains { clean.hasPrefix($0) }
    }

    static func shouldQueryOpenBD(isbn: String?, lang: String?) -> Bool {
        lang == "ja" || isbnCountryMatches(isbn, prefixes13: ["9784", "9794"], prefixes10: ["4"])
    }

    static func shouldQueryDNB(isbn: String?, lang: String?) -> Bool {
        lang == "de" || isbnCountryMatches(isbn, prefixes13: ["9783", "9793"], prefixes10: ["3"])
    }

    static func shouldQueryBnF(isbn: String?, lang: String?) -> Bool {
        lang == "fr" || isbnCountryMatches(isbn, prefixes13: ["9782", "9792"], prefixes10: ["2"])
    }

    /// Normalizes `"Herbert, Frank (1920-1986). Auteur"` or `"夏目, 漱石, 1867-1916"` to `"Frank Herbert"` / `"夏目 漱石"`.
    static func flipAuthorName(_ raw: String) -> String {
        var s = raw.precomposedStringWithCanonicalMapping.trimmingCharacters(in: .whitespacesAndNewlines)
        if let dotRange = s.range(of: #"\)\s*\.\s+.+$"#, options: .regularExpression) {
            s.removeSubrange(dotRange.lowerBound..<s.endIndex)
            s += ")"
        }
        s = s.replacingOccurrences(of: #"\s*\(\d{4}[-–]?\d{0,4}\)"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #",\s*\d{4}[-–]?\d{0,4}\s*$"#, with: "", options: .regularExpression)
        s = s.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",")))
        let isCJK = s.unicodeScalars.contains {
            (0x3040...0x30FF).contains($0.value) || (0x4E00...0x9FFF).contains($0.value)
        }
        let parts = s.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if parts.count >= 2 {
            if isCJK { return parts.joined(separator: " ") }
            if parts.count == 2 { return "\(parts[1]) \(parts[0])" }
        }
        return s
    }

    /// A volume number of 1000+ is a publisher imprint's running number ("Diogenes Taschenbuch 22953"), not a series: no series.
    static func parseSeriesString(_ raw: String) -> (String?, Double?) {
        let s = raw.precomposedStringWithCanonicalMapping
            .replacingOccurrences(of: "\u{0098}", with: "")
            .replacingOccurrences(of: "\u{009C}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if s.contains(/\d{4,}\s*$/) { return (nil, nil) }
        let patterns = [
            #"^(.+?)\s*(?:,|;|\s-\s)?\s*(?:#|book|bd\.?|vol\.?|tome|band)\s*(\d+(?:\.\d+)?)\s*$"#,
            #"^(.+?)\s*;\s*(\d+(?:\.\d+)?)\s*$"#,
            #"^(.+?)\s*\(\s*(\d+(?:\.\d+)?)\s*\)\s*$"#,
        ]
        for p in patterns {
            if let regex = try? NSRegularExpression(pattern: p, options: [.caseInsensitive]),
               let match = regex.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
               let r1 = Range(match.range(at: 1), in: s),
               let r2 = Range(match.range(at: 2), in: s),
               let num = Double(s[r2]), num > 0 {
                if num >= 1000 { return (nil, nil) }
                let name = s[r1].trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;")))
                if !name.isEmpty { return (name, num) }
            }
        }
        return (s, nil)
    }

    static func extractNumber(_ raw: String) -> Double? {
        guard let m = raw.firstMatch(of: /\d+(?:\.\d+)?/), let val = Double(m.0), val > 0, val < 1000 else { return nil }
        return val
    }

    static func matchesAuthorAndTitle(title: String, authors: [String], wantedTitle: String?, wantedAuthor: String?) -> Bool {
        if let wantedAuthor, !wantedAuthor.isEmpty,
           let surname = wantedAuthor.split(separator: " ").last?.lowercased() {
            let joined = authors.joined(separator: " ").lowercased()
            if !joined.contains(surname) { return false }
        }
        if let wantedTitle, !wantedTitle.isEmpty {
            let lowerTitle = title.lowercased()
            let words = wantedTitle.lowercased().split { !$0.isLetter && !$0.isNumber }.filter { $0.count >= 4 }
            if !words.isEmpty {
                if !words.contains(where: { lowerTitle.contains($0) }) { return false }
            } else {
                let normWanted = wantedTitle.lowercased().filter { $0.isLetter || $0.isNumber }
                let normTitle = lowerTitle.filter { $0.isLetter || $0.isNumber }
                if !normWanted.isEmpty && !normTitle.contains(normWanted) { return false }
            }
        }
        return true
    }

    private static func formatISODate(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if s.hasPrefix("-"), s.count >= 5 { return nil }
        if s.count >= 10, s.dropFirst(4).first == "-", s.dropFirst(7).first == "-" {
            let date = String(s.prefix(10))
            if date.hasSuffix("-01-01"), s.contains("T00:00:00Z") { return String(date.prefix(4)) }
            return date
        }
        if s.count >= 4, s.prefix(4).allSatisfy(\.isNumber) { return String(s.prefix(4)) }
        return s
    }

    private static func cqlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: " ").replacingOccurrences(of: "\"", with: " ")
    }

    // MARK: Inventaire

    static func inventaireSearch(isbn: String?, title: String?, author: String?, lang: String?,
                                 session: URLSession) async -> [InventaireHit] {
        if let isbn {
            var comp = URLComponents(string: "https://inventaire.io/api/entities")!
            comp.queryItems = [
                URLQueryItem(name: "action", value: "by-uris"),
                URLQueryItem(name: "uris", value: "isbn:\(isbn)"),
                URLQueryItem(name: "relatives", value: "wdt:P629|wdt:P50|wdt:P179|wdt:P123"),
            ]
            guard let json = await fetchJSON(comp.url!, timeout: 8, session: session) else { return [] }
            return parseInventaireEntities(json, lang: lang)
        }
        let queryText = [title, author].compactMap { $0 }.joined(separator: " ").trimmingCharacters(in: .whitespaces)
        guard !queryText.isEmpty else { return [] }
        var searchURL = URLComponents(string: "https://inventaire.io/api/search")!
        searchURL.queryItems = [
            URLQueryItem(name: "types", value: "work"),
            URLQueryItem(name: "search", value: queryText),
            URLQueryItem(name: "limit", value: "5"),
        ]
        guard let searchJSON = await fetchJSON(searchURL.url!, timeout: 8, session: session),
              let results = searchJSON["results"] as? [[String: Any]] else { return [] }
        let uris = Array(results.compactMap { $0["uri"] as? String }.prefix(3))
        guard !uris.isEmpty else { return [] }

        var entitiesURL = URLComponents(string: "https://inventaire.io/api/entities")!
        entitiesURL.queryItems = [
            URLQueryItem(name: "action", value: "by-uris"),
            URLQueryItem(name: "uris", value: uris.joined(separator: "|")),
            URLQueryItem(name: "relatives", value: "wdt:P50|wdt:P179|wdt:P123"),
        ]
        guard let json = await fetchJSON(entitiesURL.url!, timeout: 8, session: session) else { return [] }
        return parseInventaireEntities(json, lang: lang).filter {
            matchesAuthorAndTitle(title: $0.candidate.title, authors: $0.candidate.authors, wantedTitle: title, wantedAuthor: author)
        }
    }

    static func parseInventaireEntities(_ json: [String: Any], lang: String?) -> [InventaireHit] {
        guard let entities = json["entities"] as? [String: [String: Any]] else { return [] }

        func label(_ entity: [String: Any]) -> String? {
            guard let labels = entity["labels"] as? [String: String] else { return nil }
            if let lang, let l = labels[lang], !l.isEmpty { return l }
            if let en = labels["en"], !en.isEmpty { return en }
            if let fc = labels["fromclaims"], !fc.isEmpty { return fc }
            return labels.keys.sorted().compactMap { labels[$0] }.first { !$0.isEmpty }
        }

        func claims(_ entity: [String: Any], _ prop: String) -> [String] {
            (entity["claims"] as? [String: Any])?[prop] as? [String] ?? []
        }

        func resolveLabels(_ uris: [String]) -> [String] {
            var out: [String] = []
            for u in uris {
                if let target = entities[u], let name = label(target), !out.contains(name) { out.append(name) }
            }
            return out
        }

        func coverURL(_ entity: [String: Any]) -> URL? {
            guard let raw = (entity["image"] as? [String: Any])?["url"] as? String, !raw.isEmpty else { return nil }
            let full = raw.hasPrefix("/img/") ? "https://inventaire.io\(raw)" : raw
            guard let url = URL(string: full), url.scheme == "https" else { return nil }
            return url
        }

        let editions = entities.values.filter { ($0["type"] as? String) == "edition" }
        if !editions.isEmpty {
            return editions.compactMap { ed in
                let work = claims(ed, "wdt:P629").first.flatMap { entities[$0] }
                guard let title = claims(ed, "wdt:P1476").first ?? label(ed) ?? work.flatMap(label), !title.isEmpty else { return nil }
                let authorURIs = claims(ed, "wdt:P50") + (work.map { claims($0, "wdt:P50") } ?? [])
                let seriesURI = work.flatMap { claims($0, "wdt:P179").first } ?? claims(ed, "wdt:P179").first
                let seriesName = seriesURI.flatMap { entities[$0] }.flatMap(label)
                let ordinal = (work.flatMap { claims($0, "wdt:P1545").first } ?? claims(ed, "wdt:P1545").first).flatMap(Double.init)
                let publisher = resolveLabels(claims(ed, "wdt:P123")).first
                let pubDate = formatISODate(claims(ed, "wdt:P577").first ?? work.flatMap { claims($0, "wdt:P577").first })
                let isbn = (claims(ed, "wdt:P212") + claims(ed, "wdt:P957")).compactMap(cleanISBN).first
                let olWork = work.flatMap { claims($0, "wdt:P648").first }.flatMap { $0.wholeMatch(of: /OL\d+W/) != nil ? $0 : nil }
                let wdID = (work?["wdId"] as? String) ?? (ed["wdId"] as? String)
                return InventaireHit(
                    candidate: MetadataCandidate(
                        title: title,
                        authors: resolveLabels(authorURIs),
                        publisher: publisher,
                        publishedDate: pubDate,
                        isbn: isbn,
                        coverURL: coverURL(ed) ?? work.flatMap(coverURL),
                        series: seriesName,
                        seriesIndex: ordinal,
                        language: (ed["originalLang"] as? String).flatMap(iso2Language),
                        source: .inventaire),
                    wikidataID: wdID,
                    olWorkID: olWork)
            }
        }

        return entities.values.filter { ($0["type"] as? String) == "work" }.compactMap { work in
            guard let title = label(work), !title.isEmpty else { return nil }
            let seriesName = claims(work, "wdt:P179").first.flatMap { entities[$0] }.flatMap(label)
            let ordinal = claims(work, "wdt:P1545").first.flatMap(Double.init)
            let olWork = claims(work, "wdt:P648").first.flatMap { $0.wholeMatch(of: /OL\d+W/) != nil ? $0 : nil }
            return InventaireHit(
                candidate: MetadataCandidate(
                    title: title,
                    authors: resolveLabels(claims(work, "wdt:P50")),
                    publisher: resolveLabels(claims(work, "wdt:P123")).first,
                    publishedDate: formatISODate(claims(work, "wdt:P577").first),
                    coverURL: coverURL(work),
                    series: seriesName,
                    seriesIndex: ordinal,
                    language: (work["originalLang"] as? String).flatMap(iso2Language),
                    source: .inventaire),
                wikidataID: work["wdId"] as? String,
                olWorkID: olWork)
        }
    }

    // MARK: Wikidata (Indexed SPARQL VALUES + wbsearchentities fallback)

    static func wikidataEnrich(workIDs: [String], qIDs: [String], title: String?, author: String?, lang: String?,
                               session: URLSession) async -> [WikidataHit] {
        let validWorks = workIDs.filter { $0.wholeMatch(of: /OL\d+W/) != nil }
        var validQs = qIDs.filter { $0.wholeMatch(of: /Q\d+/) != nil }
        var usedEntitySearch = false

        if validWorks.isEmpty && validQs.isEmpty {
            guard let title, !title.isEmpty else { return [] }
            usedEntitySearch = true
            var searchURL = URLComponents(string: "https://www.wikidata.org/w/api.php")!
            searchURL.queryItems = [
                URLQueryItem(name: "action", value: "wbsearchentities"),
                URLQueryItem(name: "search", value: title),
                URLQueryItem(name: "language", value: lang ?? "en"),
                URLQueryItem(name: "format", value: "json"),
                URLQueryItem(name: "limit", value: "5"),
            ]
            guard let searchJSON = await fetchJSON(searchURL.url!, timeout: 8, session: session),
                  let list = searchJSON["search"] as? [[String: Any]] else { return [] }
            validQs = list.compactMap { $0["id"] as? String }.filter { $0.wholeMatch(of: /Q\d+/) != nil }
        }

        guard !validWorks.isEmpty || !validQs.isEmpty else { return [] }

        var clauses: [String] = []
        if !validQs.isEmpty {
            let values = validQs.map { "wd:\($0)" }.joined(separator: " ")
            clauses.append("{ VALUES ?item { \(values) } }")
        }
        if !validWorks.isEmpty {
            let values = validWorks.map { "\"\($0)\"" }.joined(separator: " ")
            clauses.append("{ VALUES ?ol { \(values) } ?item wdt:P648 ?ol . }")
        }
        let matchBlock = clauses.count == 1 ? clauses[0] : "{ \(clauses.joined(separator: " UNION ")) }"
        let sparqlLang = (lang?.wholeMatch(of: /[a-z]{2}/) != nil && lang != "en") ? "\(lang!),en" : "en"

        let sparql = """
            SELECT ?item ?itemLabel ?authorLabel ?seriesLabel ?ordinal ?pubDate ?publisherLabel ?genreLabel ?isbn13 ?ol WHERE {
              \(matchBlock)
              OPTIONAL { ?item wdt:P50 ?author . }
              OPTIONAL { ?item p:P179 ?st . ?st ps:P179 ?series . OPTIONAL { ?st pq:P1545 ?ordinal . } }
              OPTIONAL { ?item wdt:P577 ?pubDate . }
              OPTIONAL { ?item wdt:P123 ?publisher . }
              OPTIONAL { ?item wdt:P136 ?genre . }
              OPTIONAL { ?item wdt:P212 ?isbn13 . }
              OPTIONAL { ?item wdt:P648 ?ol . }
              SERVICE wikibase:label { bd:serviceParam wikibase:language "\(sparqlLang)". }
            } LIMIT 50
            """

        var sparqlURL = URLComponents(string: "https://query.wikidata.org/sparql")!
        sparqlURL.queryItems = [
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "query", value: sparql),
        ]
        guard let json = await fetchJSON(sparqlURL.url!, accept: "application/sparql-results+json", timeout: 8, session: session) else {
            return []
        }
        let hits = parseWikidataSPARQL(json)
        guard usedEntitySearch else { return hits }
        return hits.filter {
            !$0.candidate.authors.isEmpty &&
                matchesAuthorAndTitle(title: $0.candidate.title, authors: $0.candidate.authors,
                                      wantedTitle: title, wantedAuthor: author)
        }
    }

    static func parseWikidataSPARQL(_ json: [String: Any]) -> [WikidataHit] {
        guard let bindings = (json["results"] as? [String: Any])?["bindings"] as? [[String: Any]] else { return [] }

        func val(_ b: [String: Any], _ key: String) -> String? {
            (b[key] as? [String: Any])?["value"] as? String
        }
        func labelVal(_ b: [String: Any], _ key: String) -> String? {
            guard let s = val(b, key), !s.isEmpty, s.wholeMatch(of: /Q\d+/) == nil else { return nil }
            return s
        }

        struct Group {
            var qID: String
            var title: String?
            var authors: [String] = []
            var series: [(String, Double?)] = []
            var publisher: String?
            var pubDate: String?
            var genres: [String] = []
            var isbn: String?
            var olWorkID: String?
        }

        var order: [String] = []
        var groups: [String: Group] = [:]

        for b in bindings {
            guard let uri = val(b, "item"),
                  let q = uri.split(separator: "/").last.map(String.init),
                  q.wholeMatch(of: /Q\d+/) != nil else { continue }
            if groups[q] == nil {
                order.append(q)
                groups[q] = Group(qID: q)
            }
            var g = groups[q]!
            g.title = g.title ?? labelVal(b, "itemLabel")
            if let a = labelVal(b, "authorLabel"), !g.authors.contains(a) { g.authors.append(a) }
            if let s = labelVal(b, "seriesLabel") {
                let ord = val(b, "ordinal").flatMap(extractNumber)
                if !g.series.contains(where: { $0.0 == s && $0.1 == ord }) { g.series.append((s, ord)) }
            }
            g.publisher = g.publisher ?? labelVal(b, "publisherLabel")
            g.pubDate = g.pubDate ?? formatISODate(val(b, "pubDate"))
            if let gen = labelVal(b, "genreLabel"), g.genres.count < 10, !g.genres.contains(gen) { g.genres.append(gen) }
            g.isbn = g.isbn ?? val(b, "isbn13").flatMap(cleanISBN)
            if g.olWorkID == nil, let ol = val(b, "ol"), ol.wholeMatch(of: /OL\d+W/) != nil { g.olWorkID = ol }
            groups[q] = g
        }

        return order.compactMap { q in
            guard let g = groups[q], let title = g.title, !title.isEmpty else { return nil }
            let chosenSeries = g.series.first(where: { $0.1 != nil }) ?? g.series.first
            return WikidataHit(
                candidate: MetadataCandidate(
                    title: title,
                    authors: g.authors,
                    publisher: g.publisher,
                    publishedDate: g.pubDate,
                    isbn: g.isbn,
                    subjects: g.genres,
                    series: chosenSeries?.0,
                    seriesIndex: chosenSeries?.1,
                    source: .wikidata),
                qID: g.qID,
                olWorkID: g.olWorkID)
        }
    }

    // MARK: Crossref (Academic / Technical Books & Monographs)

    static func crossrefSearch(isbn: String?, title: String?, author: String?, session: URLSession) async -> [MetadataCandidate] {
        var comp = URLComponents(string: "https://api.crossref.org/works")!
        let bookTypes = "type:book,type:monograph,type:edited-book,type:reference-book"
        var items = [URLQueryItem(name: "rows", value: "5")]
        if let isbn {
            items.append(URLQueryItem(name: "filter", value: "isbn:\(isbn),\(bookTypes)"))
        } else {
            guard let title, !title.isEmpty else { return [] }
            items.append(URLQueryItem(name: "filter", value: bookTypes))
            items.append(URLQueryItem(name: "query.title", value: title))
            if let author, !author.isEmpty { items.append(URLQueryItem(name: "query.author", value: author)) }
        }
        comp.queryItems = items
        guard let json = await fetchJSON(comp.url!, timeout: 8, session: session) else { return [] }
        let parsed = parseCrossref(json)
        if isbn != nil { return parsed }
        return parsed.filter {
            matchesAuthorAndTitle(title: $0.title, authors: $0.authors, wantedTitle: title, wantedAuthor: author)
        }
    }

    static func parseCrossref(_ json: [String: Any]) -> [MetadataCandidate] {
        guard let items = (json["message"] as? [String: Any])?["items"] as? [[String: Any]] else { return [] }
        return items.compactMap { item in
            guard let baseTitle = (item["title"] as? [String])?.first, !baseTitle.isEmpty else { return nil }
            let subtitle = (item["subtitle"] as? [String])?.first?.trimmingCharacters(in: .whitespacesAndNewlines)
            let fullTitle = if let subtitle, !subtitle.isEmpty,
                               !baseTitle.localizedCaseInsensitiveContains(subtitle) {
                "\(baseTitle): \(subtitle)"
            } else {
                baseTitle
            }
            let authors = (item["author"] as? [[String: Any]] ?? []).compactMap { a -> String? in
                let full = [a["given"] as? String, a["family"] as? String].compactMap { $0 }.joined(separator: " ")
                let name = full.isEmpty ? (a["name"] as? String ?? "") : full
                return name.isEmpty ? nil : name
            }
            let dateParts = (["published-print", "published-online", "published", "issued"].compactMap {
                ((item[$0] as? [String: Any])?["date-parts"] as? [[Int]])?.first
            }).first
            let publishedDate: String? = dateParts.flatMap { parts in
                guard !parts.isEmpty else { return nil }
                return parts.prefix(3).enumerated().map { idx, n in
                    idx == 0 ? String(format: "%04d", n) : String(format: "%02d", n)
                }.joined(separator: "-")
            }
            let typedISBNs = (item["isbn-type"] as? [[String: Any]] ?? []).compactMap { ($0["value"] as? String).flatMap(cleanISBN) }
            let plainISBNs = (item["ISBN"] as? [String] ?? []).compactMap(cleanISBN)
            let allISBNs = typedISBNs + plainISBNs
            let isbn = allISBNs.first { $0.count == 13 } ?? allISBNs.first
            let abstract = (item["abstract"] as? String).map(plainText).flatMap { $0.isEmpty ? nil : $0 }
            return MetadataCandidate(
                title: fullTitle,
                authors: authors,
                publisher: item["publisher"] as? String,
                publishedDate: publishedDate,
                description: abstract,
                isbn: isbn,
                subjects: Array((item["subject"] as? [String] ?? []).prefix(10)),
                language: (item["language"] as? String).flatMap(iso2Language),
                source: .crossref)
        }
    }

    // MARK: ISFDB (Speculative Fiction, ISBN-only XML)

    static func isfdbSearch(isbn: String, session: URLSession) async -> [MetadataCandidate] {
        guard let url = URL(string: "https://www.isfdb.org/cgi-bin/rest/getpub.cgi?\(isbn)"),
              let data = await fetchXML(url, timeout: 8, session: session) else { return [] }
        return parseISFDB(data)
    }

    static func parseISFDB(_ data: Data) -> [MetadataCandidate] {
        // Cloudflare appends a <script> tag after </ISFDB>; slice to the closing root tag before XML parsing.
        let closing = Data("</ISFDB>".utf8)
        let xmlData = data.range(of: closing).map { Data(data[..<$0.upperBound]) } ?? data
        guard let root = try? XMLNode.parse(xmlData) else { return [] }
        return root.all("Publication").compactMap { pub -> MetadataCandidate? in
            guard let rawTitle = pub.child("Title")?.trimmedText, !rawTitle.isEmpty else { return nil }
            let parsedTitle = SeriesParser.parse(rawTitle)
            let authors = pub.child("Authors")?.all("Author").map(\.trimmedText).filter { !$0.isEmpty } ?? []
            var year = pub.child("Year")?.trimmedText
            if year?.caseInsensitiveCompare("date unknown") == .orderedSame || year?.isEmpty == true { year = nil }
            while let y = year, y.hasSuffix("-00") { year = String(y.dropLast(3)) }
            let cover = (pub.child("Image")?.trimmedText).flatMap(URL.init(string:)).flatMap { $0.scheme == "https" ? $0 : nil }
            let publisher = pub.child("Publisher")?.trimmedText
            return MetadataCandidate(
                title: parsedTitle?.title ?? rawTitle,
                authors: authors,
                publisher: publisher?.isEmpty == true ? nil : publisher,
                publishedDate: year,
                isbn: (pub.child("Isbn")?.trimmedText).flatMap(cleanISBN),
                coverURL: cover,
                series: parsedTitle?.series,
                seriesIndex: parsedTitle?.index,
                source: .isfdb)
        }
    }

    // MARK: BookBrainz

    static func bookBrainzSearch(title: String?, author: String?, session: URLSession) async -> [MetadataCandidate] {
        let q = [title, author].compactMap { $0 }.joined(separator: " ").trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return [] }
        var comp = URLComponents(string: "https://bookbrainz.org/search/search")!
        comp.queryItems = [URLQueryItem(name: "q", value: q), URLQueryItem(name: "collection", value: "edition")]
        guard let json = await fetchJSON(comp.url!, timeout: 8, session: session) else { return [] }
        return parseBookBrainz(json).filter {
            matchesAuthorAndTitle(title: $0.title, authors: $0.authors, wantedTitle: title, wantedAuthor: author)
        }
    }

    static func parseBookBrainz(_ json: [String: Any]) -> [MetadataCandidate] {
        guard let results = json["results"] as? [[String: Any]] else { return [] }
        return results.compactMap { item in
            let type = item["type"] as? String
            guard type == "EditionGroup" || type == "Edition",
                  let name = item["name"] as? String, !name.isEmpty else { return nil }
            let isbns = ((item["identifierSet"] as? [String: Any])?["identifiers"] as? [[String: Any]] ?? [])
                .compactMap { ($0["value"] as? String).flatMap(cleanISBN) }
            let lang = ((item["defaultAlias"] as? [String: Any])?["language"] as? [String: Any])?["isoCode1"] as? String
            return MetadataCandidate(
                title: name,
                authors: item["authors"] as? [String] ?? [],
                isbn: isbns.first { $0.count == 13 } ?? isbns.first,
                language: lang.flatMap(iso2Language),
                source: .bookBrainz)
        }
    }

    // MARK: OpenBD (Japanese, ISBN-only)

    static func openBDSearch(isbn: String, session: URLSession) async -> [MetadataCandidate] {
        var comp = URLComponents(string: "https://api.openbd.jp/v1/get")!
        comp.queryItems = [URLQueryItem(name: "isbn", value: isbn)]
        guard let json = await fetchJSONValue(comp.url!, timeout: 8, session: session) else { return [] }
        return parseOpenBD(json)
    }

    static func parseOpenBD(_ json: Any) -> [MetadataCandidate] {
        guard let array = json as? [Any], let item = array.first as? [String: Any],
              let summary = item["summary"] as? [String: Any],
              let title = summary["title"] as? String, !title.isEmpty else { return [] }
        let authorRaw = summary["author"] as? String ?? ""
        let authors = authorRaw.isEmpty ? [] : authorRaw.components(separatedBy: "／").map(flipAuthorName).filter { !$0.isEmpty }
        let rawDate = (summary["pubdate"] as? String)?.filter(\.isNumber) ?? ""
        let pubDate: String? = switch rawDate.count {
        case 8: "\(rawDate.prefix(4))-\(rawDate.dropFirst(4).prefix(2))-\(rawDate.suffix(2))"
        case 6: "\(rawDate.prefix(4))-\(rawDate.suffix(2))"
        case 4: rawDate
        default: nil
        }
        let cover = (summary["cover"] as? String).flatMap { $0.isEmpty ? nil : URL(string: $0) }.flatMap { $0.scheme == "https" ? $0 : nil }
        let seriesRaw = (summary["series"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let series = seriesRaw?.isEmpty == true ? nil : seriesRaw
        let seriesIndex = (summary["volume"] as? String).flatMap(extractNumber)

        let texts = ((item["onix"] as? [String: Any])?["CollateralDetail"] as? [String: Any])?["TextContent"] as? [[String: Any]] ?? []
        let chosenText = texts.first { ($0["TextType"] as? String) == "03" }
            ?? texts.first { ($0["TextType"] as? String) == "02" }
            ?? texts.first
        let desc = (chosenText?["Text"] as? String).map(plainText).flatMap { $0.isEmpty ? nil : $0 }

        return [MetadataCandidate(
            title: title,
            authors: authors,
            publisher: (summary["publisher"] as? String).flatMap { $0.isEmpty ? nil : $0 },
            publishedDate: pubDate,
            description: desc,
            isbn: (summary["isbn"] as? String).flatMap(cleanISBN),
            coverURL: cover,
            series: series,
            seriesIndex: seriesIndex,
            language: "ja",
            source: .openBD)]
    }

    // MARK: DNB SRU (German, MARC21-xml)

    static func dnbSearch(isbn: String?, title: String?, author: String?, session: URLSession) async -> [MetadataCandidate] {
        let query: String
        if let isbn {
            query = "isbn=\(isbn)"
        } else if let title, !title.isEmpty {
            if let author, !author.isEmpty {
                query = "tit=\"\(cqlEscape(title))\" and per=\"\(cqlEscape(author))\""
            } else {
                query = "tit=\"\(cqlEscape(title))\""
            }
        } else {
            return []
        }
        var comp = URLComponents(string: "https://services.dnb.de/sru/dnb")!
        comp.queryItems = [
            URLQueryItem(name: "version", value: "1.1"),
            URLQueryItem(name: "operation", value: "searchRetrieve"),
            URLQueryItem(name: "query", value: query),
            URLQueryItem(name: "recordSchema", value: "MARC21-xml"),
            URLQueryItem(name: "maximumRecords", value: "5"),
        ]
        guard let data = await fetchXML(comp.url!, timeout: 8, session: session) else { return [] }
        return parseDNB(data)
    }

    static func parseDNB(_ data: Data) -> [MetadataCandidate] {
        guard let root = try? XMLNode.parse(data) else { return [] }

        func clean(_ s: String) -> String {
            s.precomposedStringWithCanonicalMapping
                .replacingOccurrences(of: "\u{0098}", with: "")
                .replacingOccurrences(of: "\u{009C}", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func subfields(_ df: XMLNode, _ code: String) -> [String] {
            df.children.filter { $0.name == "subfield" && $0["code"] == code }
                .map { clean($0.trimmedText) }.filter { !$0.isEmpty }
        }

        return root.all("record").filter { $0.child("datafield") != nil }.compactMap { rec -> MetadataCandidate? in
            let fields = rec.children.filter { $0.name == "datafield" }
            func firstDF(_ tag: String) -> XMLNode? { fields.first { $0["tag"] == tag } }

            guard let title = firstDF("245").flatMap({ subfields($0, "a").first }), !title.isEmpty else { return nil }
            var authors: [String] = []
            for df in fields where df["tag"] == "100" || (df["tag"] == "700" && subfields(df, "4").contains("aut")) {
                if let a = subfields(df, "a").first {
                    let name = flipAuthorName(a)
                    if !name.isEmpty, !authors.contains(name) { authors.append(name) }
                }
            }
            let pubNode = firstDF("264") ?? firstDF("260")
            let publisher = pubNode.flatMap { subfields($0, "b").first }
            let pubDate = pubNode.flatMap { subfields($0, "c").first }?
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "[]")))
            let isbns = fields.filter { $0["tag"] == "020" }.flatMap { subfields($0, "a") }.compactMap(cleanISBN)
            let seriesNode = firstDF("490") ?? firstDF("830")
            let series = seriesNode.flatMap { subfields($0, "a").first }
            let seriesIndex = seriesNode.flatMap { subfields($0, "v").first }.flatMap(extractNumber)
            let desc = firstDF("520").flatMap { subfields($0, "a").first }
            var subjects: [String] = []
            for df in fields where df["tag"] == "655" || df["tag"] == "650" {
                for s in subfields(df, "a") where s != "Fiktionale Darstellung" && subjects.count < 10 {
                    if !subjects.contains(where: { $0.caseInsensitiveCompare(s) == .orderedSame }) { subjects.append(s) }
                }
            }
            let lang = firstDF("041").flatMap { subfields($0, "a").first }.flatMap(iso2Language)

            return MetadataCandidate(
                title: title,
                authors: authors,
                publisher: publisher,
                publishedDate: pubDate?.isEmpty == true ? nil : pubDate,
                description: desc,
                isbn: isbns.first { $0.count == 13 } ?? isbns.first,
                subjects: subjects,
                series: series,
                seriesIndex: seriesIndex,
                language: lang,
                source: .dnb)
        }
    }

    // MARK: BnF SRU (French, Dublin Core)

    static func bnfSearch(isbn: String?, title: String?, author: String?, session: URLSession) async -> [MetadataCandidate] {
        let query: String
        if let isbn {
            query = "bib.isbn all \"\(isbn)\""
        } else if let title, !title.isEmpty {
            if let author, !author.isEmpty {
                query = "bib.title all \"\(cqlEscape(title))\" and bib.author all \"\(cqlEscape(author))\" and bib.doctype all \"a\""
            } else {
                query = "bib.title all \"\(cqlEscape(title))\" and bib.doctype all \"a\""
            }
        } else {
            return []
        }
        var comp = URLComponents(string: "https://catalogue.bnf.fr/api/SRU")!
        comp.queryItems = [
            URLQueryItem(name: "version", value: "1.2"),
            URLQueryItem(name: "operation", value: "searchRetrieve"),
            URLQueryItem(name: "query", value: query),
            URLQueryItem(name: "recordSchema", value: "dublincore"),
            URLQueryItem(name: "maximumRecords", value: "5"),
        ]
        guard let data = await fetchXML(comp.url!, timeout: 8, session: session) else { return [] }
        return parseBnF(data)
    }

    static func parseBnF(_ data: Data) -> [MetadataCandidate] {
        guard let root = try? XMLNode.parse(data) else { return [] }
        return root.all("dc").compactMap { dc -> MetadataCandidate? in
            let types = dc.all("type").map { $0.trimmedText.lowercased() }
            if types.contains(where: { $0.contains("sound") || $0.contains("enregistrement sonore") || $0.contains("video") }) {
                return nil
            }
            guard let rawTitle = dc.child("title")?.trimmedText, !rawTitle.isEmpty else { return nil }
            let title = rawTitle.components(separatedBy: " / ").first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? rawTitle
            guard !title.isEmpty else { return nil }

            let authors = dc.all("creator").map(\.trimmedText).map(flipAuthorName).filter { !$0.isEmpty }
            let publisher = dc.child("publisher")?.trimmedText
                .replacingOccurrences(of: #"\s*\([^)]*\)\s*$"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let pubDate = dc.child("date")?.trimmedText
            let isbns = dc.all("identifier").map(\.trimmedText)
                .filter { $0.uppercased().hasPrefix("ISBN") }
                .compactMap(cleanISBN)

            var series: String?
            var seriesIndex: Double?
            var descParts: [String] = []
            for d in dc.all("description").map(\.trimmedText) where !d.isEmpty {
                if d.lowercased().hasPrefix("collection : ") {
                    let body = String(d.dropFirst(13))
                    let parts = body.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
                    if let s = parts.first, !s.isEmpty {
                        series = s
                        seriesIndex = parts.dropFirst().first.flatMap(extractNumber)
                    }
                } else {
                    descParts.append(d)
                }
            }
            var subjects: [String] = []
            for s in dc.all("subject").map(\.trimmedText) where !s.isEmpty && subjects.count < 10 {
                if !subjects.contains(where: { $0.caseInsensitiveCompare(s) == .orderedSame }) { subjects.append(s) }
            }
            let lang = (dc.child("language")?.trimmedText).flatMap(iso2Language)

            return MetadataCandidate(
                title: title,
                authors: authors,
                publisher: publisher?.isEmpty == true ? nil : publisher,
                publishedDate: pubDate?.isEmpty == true ? nil : pubDate,
                description: descParts.isEmpty ? nil : descParts.joined(separator: "\n"),
                isbn: isbns.first { $0.count == 13 } ?? isbns.first,
                subjects: subjects,
                series: series,
                seriesIndex: seriesIndex,
                language: lang,
                source: .bnf)
        }
    }
}
