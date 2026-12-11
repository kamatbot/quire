// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import Testing
@testable import LibraryCore

struct MetadataSourcesTests {

    @Test func openLibraryWorkRedirectAndEditionSeries() async throws {
        let (session, requested) = StubProtocol.isolated([
            "openlibrary.org/search.json": Data(#"""
                {"docs":[
                  {"key":"/works/OL893415W","title":"Dune","author_name":["Frank Herbert"],
                   "first_sentence":["A beginning is the time for taking the most delicate care."],
                   "editions":{"docs":[{"key":"/books/OL7353617M","title":"Dune","language":["eng"],"isbn":["9780441013593"]}]}},
                  {"key":"/works/OL5738148W","title":"The Final Empire","author_name":["Brandon Sanderson"],
                   "editions":{"docs":[{"key":"/books/OL3418158M","title":"The Final Empire","language":["eng"]}]}}
                ]}
                """#.utf8),
            "openlibrary.org/works/OL893415W.json": Data(#"""
                {"type":{"key":"/type/redirect"},"location":"/works/OL893414W"}
                """#.utf8),
            "openlibrary.org/works/OL893414W.json": Data(#"""
                {"key":"/works/OL893414W","description":"Set on the desert planet Arrakis.","subjects":["Sandworms","Arrakis"]}
                """#.utf8),
            "openlibrary.org/books/OL7353617M.json": Data(#"""
                {"key":"/books/OL7353617M","series":["Dune Chronicles #1"],"publishers":["Ace"],
                 "publish_date":"August 2005","covers":[-1,11481354],"languages":[{"key":"/languages/eng"}]}
                """#.utf8),
            "openlibrary.org/works/OL5738148W.json": Data(#"""
                {"key":"/works/OL5738148W","description":{"type":"/type/text","value":"A heist in a world of ash."}}
                """#.utf8),
            "openlibrary.org/books/OL3418158M.json": Data(#"""
                {"key":"/books/OL3418158M","series":["Mistborn, Book 1"],"isbn_13":["9780765311788"]}
                """#.utf8),
        ])

        let hits = await MetadataLookup.search(title: "Dune", author: "Frank Herbert", session: session)
        try #require(hits.count == 2)
        #expect(hits[0].description == "Set on the desert planet Arrakis.")
        #expect(hits[0].series == "Dune Chronicles" && hits[0].seriesIndex == 1)
        #expect(hits[0].publisher == "Ace" && hits[0].publishedDate == "August 2005")
        #expect(hits[0].coverURL?.absoluteString == "https://covers.openlibrary.org/b/id/11481354-L.jpg")
        #expect(hits[0].subjects == ["Sandworms", "Arrakis"])
        #expect(hits[0].language == "en")

        #expect(hits[1].description == "A heist in a world of ash.")
        #expect(hits[1].series == "Mistborn" && hits[1].seriesIndex == 1)
        #expect(hits[1].isbn == "9780765311788")
        #expect(requested().contains { $0.contains("/works/OL893414W.json") })
    }

    @Test func appleBooksLookupByISBNAndSeriesParsing() async throws {
        // Exact ISBN lookup returns hit with SeriesParser title + collection fallback.
        let (session1, req1) = StubProtocol.isolated([
            "itunes.apple.com/lookup": Data(#"""
                {"results":[
                  {"wrapperType":"audiobook","trackName":"Audio Ignored","artistName":"Someone"},
                  {"wrapperType":"ebook","kind":"ebook","trackName":"Steel Sharpens (The Eternal Ephemera, Book Two)",
                   "artistName":"Davis Ashura","releaseDate":"2022-01-01T00:00:00Z",
                   "description":"<p>Book two.</p>","genres":["Fantasy","Books"],
                   "artworkUrl100":"https://is1-ssl.mzstatic.com/a/100x100bb.jpg"}
                ]}
                """#.utf8),
        ])
        let hits = await MetadataLookup.search(isbn: "9780000000001", session: session1)
        try #require(hits.count == 1)
        #expect(hits[0].source == .appleBooks && hits[0].title == "Steel Sharpens")
        #expect(hits[0].series == "The Eternal Ephemera" && hits[0].seriesIndex == 2)
        #expect(hits[0].isbn == "9780000000001")
        #expect(req1().contains { $0.contains("itunes.apple.com/lookup?isbn=9780000000001") })

        // Empty lookup falls back to /search?term=... and uses collectionName fallback.
        let (session2, req2) = StubProtocol.isolated([
            "itunes.apple.com/lookup": Data(#"{"resultCount":0,"results":[]}"#.utf8),
            "itunes.apple.com/search": Data(#"""
                {"results":[{"kind":"ebook","trackName":"The Final Empire","artistName":"Brandon Sanderson",
                  "collectionName":"Mistborn, Book 1","artworkUrl100":"https://is1-ssl.mzstatic.com/c/100x100bb.jpg"}]}
                """#.utf8),
        ])
        let fallback = await MetadataLookup.search(isbn: "9780765311788", session: session2)
        try #require(fallback.count == 1)
        #expect(fallback[0].series == "Mistborn" && fallback[0].seriesIndex == 1)
        #expect(req2().contains { $0.contains("itunes.apple.com/search") })
    }

    @Test func inventaireAndWikidataSPARQLEnrichment() async throws {
        let (session, requested) = StubProtocol.isolated([
            "inventaire.io/api/entities": Data(#"""
                {"entities":{
                  "wd:Q126719942":{"type":"edition","wdId":"Q126719942","originalLang":"en",
                    "labels":{"en":"Mistborn: The Final Empire"},
                    "claims":{"wdt:P212":["978-0-7653-1178-8"],"wdt:P629":["wd:Q2778373"],"wdt:P123":["wd:Q1786599"]},
                    "image":{"url":"/img/entities/abc123"}},
                  "wd:Q2778373":{"type":"work","wdId":"Q2778373","labels":{"en":"Mistborn: The Final Empire"},
                    "claims":{"wdt:P50":["wd:Q457608"],"wdt:P179":["wd:Q268100"],"wdt:P577":["2006-07-17"],"wdt:P648":["OL5738148W"]}},
                  "wd:Q457608":{"type":"human","labels":{"en":"Brandon Sanderson"}},
                  "wd:Q268100":{"type":"serie","labels":{"en":"Mistborn"}},
                  "wd:Q1786599":{"type":"entity","labels":{"en":"Tor Books"}}
                }}
                """#.utf8),
            "query.wikidata.org/sparql": Data(#"""
                {"results":{"bindings":[
                  {"item":{"value":"http://www.wikidata.org/entity/Q2778373"},
                   "itemLabel":{"value":"Mistborn: The Final Empire"},
                   "authorLabel":{"value":"Brandon Sanderson"},
                   "seriesLabel":{"value":"Cosmere"}},
                  {"item":{"value":"http://www.wikidata.org/entity/Q2778373"},
                   "itemLabel":{"value":"Mistborn: The Final Empire"},
                   "authorLabel":{"value":"Brandon Sanderson"},
                   "seriesLabel":{"value":"Mistborn"},
                   "ordinal":{"value":"1"},
                   "genreLabel":{"value":"fantasy"},
                   "pubDate":{"value":"2006-07-17T00:00:00Z"},
                   "ol":{"value":"OL5738148W"}}
                ]}}
                """#.utf8),
        ])

        let hits = await MetadataLookup.search(isbn: "978-0-7653-1178-8", session: session)
        try #require(hits.count == 1)
        #expect(hits[0].source == .inventaire)
        #expect(hits[0].isbn == "9780765311788")
        #expect(hits[0].authors == ["Brandon Sanderson"])
        #expect(hits[0].publisher == "Tor Books")
        #expect(hits[0].publishedDate == "2006-07-17")
        #expect(hits[0].series == "Mistborn" && hits[0].seriesIndex == 1)
        #expect(hits[0].subjects == ["fantasy"])
        #expect(hits[0].coverURL?.absoluteString == "https://inventaire.io/img/entities/abc123")
        #expect(requested().contains { $0.contains("query.wikidata.org/sparql") && $0.contains("wd:Q2778373") })
    }

    @Test func wikidataFallbackSearchAndInjectionGuard() async throws {
        // Guard against SPARQL injection characters in IDs.
        let (guardedSession, guardedReq) = StubProtocol.isolated([:])
        let empty = await MetadataLookup.wikidataEnrich(
            workIDs: ["OL1W\" } ; DROP"], qIDs: ["Q1} ?x"], title: nil, author: nil, lang: "en", session: guardedSession)
        #expect(empty.isEmpty && guardedReq().isEmpty)

        // Title search fallback uses wbsearchentities -> SPARQL VALUES and filters non-book entities without authors.
        let (session, _) = StubProtocol.isolated([
            "www.wikidata.org/w/api.php": Data(#"""
                {"search":[{"id":"Q2778373"},{"id":"Q111428979"}]}
                """#.utf8),
            "query.wikidata.org/sparql": Data(#"""
                {"results":{"bindings":[
                  {"item":{"value":"http://www.wikidata.org/entity/Q111428979"},
                   "itemLabel":{"value":"The Final Empire"}},
                  {"item":{"value":"http://www.wikidata.org/entity/Q2778373"},
                   "itemLabel":{"value":"Mistborn: The Final Empire"},
                   "authorLabel":{"value":"Brandon Sanderson"},
                   "seriesLabel":{"value":"Mistborn"},
                   "ordinal":{"value":"1"},
                   "pubDate":{"value":"2006-01-01T00:00:00Z"},
                   "publisherLabel":{"value":"Tor Books"}}
                ]}}
                """#.utf8),
        ])
        let hits = await MetadataLookup.search(title: "The Final Empire", author: "Brandon Sanderson", session: session)
        try #require(hits.count == 1)
        #expect(hits[0].source == .wikidata)
        #expect(hits[0].series == "Mistborn" && hits[0].seriesIndex == 1)
        #expect(hits[0].publishedDate == "2006")
    }

    @Test func crossrefBookLookupStripsJATS() async throws {
        let (session, requested) = StubProtocol.isolated([
            "api.crossref.org/works": Data(#"""
                {"message":{"items":[{
                  "title":["Human Perception of Visual Information"],
                  "subtitle":["Psychological and Computational Perspectives"],
                  "author":[{"given":"Wilma A.","family":"Bainbridge"}],
                  "publisher":"Springer International Publishing",
                  "published-print":{"date-parts":[[2022,3,5]]},
                  "abstract":"<jats:p>Examines &amp; explains <i>visual</i> memory.</jats:p>",
                  "isbn-type":[{"value":"9783030814649","type":"print"}],
                  "subject":["Computer Vision","Psychology"],
                  "language":"en"
                }]}}
                """#.utf8),
        ])
        let hits = await MetadataLookup.search(isbn: "9783030814649", session: session)
        try #require(hits.count == 1)
        #expect(hits[0].source == .crossref)
        #expect(hits[0].title == "Human Perception of Visual Information: Psychological and Computational Perspectives")
        #expect(hits[0].authors == ["Wilma A. Bainbridge"])
        #expect(hits[0].publisher == "Springer International Publishing")
        #expect(hits[0].publishedDate == "2022-03-05")
        #expect(hits[0].description == "Examines & explains visual memory.")
        #expect(hits[0].subjects == ["Computer Vision", "Psychology"])
        #expect(hits[0].language == "en")
        #expect(requested().contains { $0.contains("type:book,type:monograph") })
    }

    @Test func isfdbStripsTrailingScriptAndNormalizesDates() async throws {
        let xml = """
            <?xml version="1.0" encoding="utf-8" ?>
            <ISFDB>
              <Records>2</Records>
              <Publications>
                <Publication>
                  <Title>The Final Empire</Title>
                  <Authors><Author>Brandon Sanderson</Author></Authors>
                  <Year>2006-07-00</Year>
                  <Isbn>076531178X</Isbn>
                  <Publisher>Tor</Publisher>
                  <Image>https://www.isfdb.org/wiki/images/d/d5/MSTBRNTHFN2006.jpg</Image>
                  <Note>First printing note should not become description.</Note>
                </Publication>
                <Publication>
                  <Title>The Well of Ascension (Mistborn, Book 2)</Title>
                  <Authors><Author>Brandon Sanderson</Author></Authors>
                  <Year>date unknown</Year>
                  <Isbn>9780765311788</Isbn>
                  <Publisher>Tor</Publisher>
                  <Image>http://insecure.example.com/cover.jpg</Image>
                </Publication>
              </Publications>
            </ISFDB>
            <script>window.__CF$cv$params={r:'test'};</script>
            """
        let (session, _) = StubProtocol.isolated([
            "www.isfdb.org": Data(xml.utf8),
        ])
        let hits = await MetadataLookup.search(isbn: "9780765311788", session: session)
        try #require(hits.count == 2)
        #expect(hits[0].source == .isfdb && hits[0].publishedDate == "2006-07")
        #expect(hits[0].description == nil)
        #expect(hits[0].coverURL?.absoluteString == "https://www.isfdb.org/wiki/images/d/d5/MSTBRNTHFN2006.jpg")
        #expect(hits[1].title == "The Well of Ascension" && hits[1].series == "Mistborn" && hits[1].seriesIndex == 2)
        #expect(hits[1].publishedDate == nil && hits[1].coverURL == nil)
    }

    @Test func bookBrainzParsesEditionGroups() async throws {
        let (session, _) = StubProtocol.isolated([
            "bookbrainz.org": Data(#"""
                {"results":[
                  {"type":"Series","name":"Dune","authors":["Frank Herbert"]},
                  {"type":"EditionGroup","name":"Dune Messiah","authors":["Frank Herbert"],
                   "defaultAlias":{"language":{"isoCode1":"en"}},
                   "identifierSet":{"identifiers":[{"value":"9780593098233"}]}},
                  {"type":"EditionGroup","name":"Unrelated Book","authors":["Other Author"]}
                ]}
                """#.utf8),
        ])
        let hits = await MetadataLookup.search(title: "Dune Messiah", author: "Frank Herbert", session: session)
        try #require(hits.count == 1)
        #expect(hits[0].source == .bookBrainz)
        #expect(hits[0].title == "Dune Messiah" && hits[0].authors == ["Frank Herbert"])
        #expect(hits[0].isbn == "9780593098233" && hits[0].language == "en")
    }

    @Test func regionalSourcesAreLanguageAndISBNGated() async throws {
        // English search must NOT hit OpenBD, DNB, or BnF.
        let (enSession, enReq) = StubProtocol.isolated([
            "openlibrary.org": Data(#"{"docs":[{"title":"Dune","author_name":["Frank Herbert"]}]}"#.utf8),
        ])
        _ = await MetadataLookup.search(isbn: "9780441013593", language: "en-US", session: enSession)
        #expect(!enReq().contains { $0.contains("api.openbd.jp") || $0.contains("services.dnb.de") || $0.contains("catalogue.bnf.fr") })

        // Japanese ISBN 9784... hits OpenBD.
        let (jaSession, _) = StubProtocol.isolated([
            "api.openbd.jp": Data(#"""
                [{"onix":{"CollateralDetail":{"TextContent":[{"TextType":"03","Text":"<p>君の名は。小説版</p>"}]}},
                  "summary":{"isbn":"9784041026229","title":"小説 君の名は。","volume":"57","series":"角川文庫",
                    "publisher":"KADOKAWA","pubdate":"201606","cover":"https://cover.openbd.jp/9784041026229.jpg",
                    "author":"新海,誠,1973-"}}]
                """#.utf8),
        ])
        let jaHits = await MetadataLookup.search(isbn: "9784041026229", session: jaSession)
        try #require(jaHits.count == 1)
        #expect(jaHits[0].source == .openBD && jaHits[0].language == "ja")
        #expect(jaHits[0].authors == ["新海 誠"])
        #expect(jaHits[0].publishedDate == "2016-06")
        #expect(jaHits[0].series == "角川文庫" && jaHits[0].seriesIndex == 57)
        #expect(jaHits[0].description == "君の名は。小説版")

        // OpenBD [null] yields nothing.
        #expect(MetadataLookup.parseOpenBD([NSNull()]).isEmpty)

        // German ISBN 9783... hits DNB with NFD normalization.
        let dnbXML = """
            <?xml version="1.0" encoding="UTF-8"?>
            <searchRetrieveResponse xmlns="http://www.loc.gov/zing/srw/">
              <records><record><recordData>
                <record xmlns="http://www.loc.gov/MARC21/slim" type="Bibliographic">
                  <datafield tag="020"><subfield code="a">9783453324473</subfield></datafield>
                  <datafield tag="041"><subfield code="a">ger</subfield></datafield>
                  <datafield tag="100"><subfield code="a">Herbert, Frank</subfield></datafield>
                  <datafield tag="245"><subfield code="a">Dune – Der Herr des Wu\u{0308}stenplaneten</subfield></datafield>
                  <datafield tag="264"><subfield code="b">Heyne</subfield><subfield code="c">[2026]</subfield></datafield>
                  <datafield tag="490"><subfield code="a">Der Wu\u{0308}stenplanet</subfield><subfield code="v">Bd. 2</subfield></datafield>
                  <datafield tag="520"><subfield code="a">Ein Klassiker.</subfield></datafield>
                  <datafield tag="655"><subfield code="a">Fiktionale Darstellung</subfield></datafield>
                  <datafield tag="655"><subfield code="a">Science Fiction</subfield></datafield>
                </record>
              </recordData></record></records>
            </searchRetrieveResponse>
            """
        let (deSession, _) = StubProtocol.isolated(["services.dnb.de": Data(dnbXML.utf8)])
        let deHits = await MetadataLookup.search(isbn: "9783453324473", session: deSession)
        try #require(deHits.count == 1)
        #expect(deHits[0].source == .dnb && deHits[0].language == "de")
        #expect(deHits[0].title == "Dune – Der Herr des Wüstenplaneten")
        #expect(deHits[0].authors == ["Frank Herbert"] && deHits[0].publisher == "Heyne" && deHits[0].publishedDate == "2026")
        #expect(deHits[0].series == "Der Wüstenplanet" && deHits[0].seriesIndex == 2)
        #expect(deHits[0].subjects == ["Science Fiction"])

        // French ISBN 9782... hits BnF, skips audio records, parses Collection series.
        let bnfXML = """
            <?xml version="1.0" encoding="UTF-8"?>
            <srw:searchRetrieveResponse xmlns:srw="http://www.loc.gov/zing/srw/">
              <srw:records>
                <srw:record><srw:recordData>
                  <oai_dc:dc xmlns:oai_dc="http://www.openarchives.org/OAI/2.0/oai_dc/" xmlns:dc="http://purl.org/dc/elements/1.1/">
                    <dc:title>L'Étranger / Albert Camus ; lu par l'auteur</dc:title>
                    <dc:type xml:lang="eng">sound recording</dc:type>
                  </oai_dc:dc>
                </srw:recordData></srw:record>
                <srw:record><srw:recordData>
                  <oai_dc:dc xmlns:oai_dc="http://www.openarchives.org/OAI/2.0/oai_dc/" xmlns:dc="http://purl.org/dc/elements/1.1/">
                    <dc:title>L'Étranger / Albert Camus</dc:title>
                    <dc:creator>Camus, Albert (1913-1960). Auteur du texte</dc:creator>
                    <dc:publisher>Gallimard (Paris)</dc:publisher>
                    <dc:date>1971</dc:date>
                    <dc:description>Collection : Folio ; 2</dc:description>
                    <dc:identifier>ISBN 9782070360024</dc:identifier>
                    <dc:language>fre</dc:language>
                    <dc:subject>Roman français</dc:subject>
                    <dc:type xml:lang="eng">text</dc:type>
                  </oai_dc:dc>
                </srw:recordData></srw:record>
              </srw:records>
            </srw:searchRetrieveResponse>
            """
        let (frSession, _) = StubProtocol.isolated(["catalogue.bnf.fr": Data(bnfXML.utf8)])
        let frHits = await MetadataLookup.search(isbn: "9782070360024", session: frSession)
        try #require(frHits.count == 1)
        #expect(frHits[0].source == .bnf && frHits[0].language == "fr")
        #expect(frHits[0].title == "L'Étranger" && frHits[0].authors == ["Albert Camus"])
        #expect(frHits[0].publisher == "Gallimard" && frHits[0].publishedDate == "1971")
        #expect(frHits[0].series == "Folio" && frHits[0].seriesIndex == 2)
        #expect(frHits[0].description == nil && frHits[0].subjects == ["Roman français"])
    }

    @Test func applyMetadataFillsMissingLanguageOnly() async throws {
        let dir = Fixtures.tempDir()
        let library = try Library(root: dir.appending(path: "Lib"))

        let noLangPDF = dir.appending(path: "nolang.pdf")
        Fixtures.pdf(to: noLangPDF, title: "Unknown Lang", author: "A. Author")
        guard case .imported(let id1) = await library.importFiles([noLangPDF])[0] else {
            Issue.record("import failed"); return
        }
        try await library.applyMetadata(MetadataCandidate(title: "Unknown Lang", language: "fr", source: .bnf), to: id1)
        #expect(try await library.metadata(of: id1)?.language == "fr")

        let enEPUB = dir.appending(path: "en.epub")
        try Fixtures.zip(Fixtures.epub3(title: "English Book", cover: nil), to: enEPUB)
        guard case .imported(let id2) = await library.importFiles([enEPUB])[0] else {
            Issue.record("import failed"); return
        }
        try await library.applyMetadata(MetadataCandidate(title: "English Book", language: "de", source: .dnb), to: id2)
        #expect(try await library.metadata(of: id2)?.language == "en")
    }

    @Test func enrichMatchesSharesWorkFieldsButNotISBN() {
        let a = MetadataCandidate(title: "Dune", authors: ["Frank Herbert"], isbn: "9780441013593", series: "Dune", seriesIndex: 1, source: .hardcover)
        let b = MetadataCandidate(title: "Dune", authors: ["Frank Herbert"], source: .appleBooks)
        let bare = MetadataCandidate(title: "Dune", source: .crossref)
        let imprint = MetadataCandidate(title: "Dune", authors: ["Frank Herbert"], series: "Ace SF", seriesIndex: 12, source: .dnb)
        let out = MetadataLookup.enrichMatches([imprint, a, b, bare])
        #expect(out[2].series == "Dune" && out[2].seriesIndex == 1)
        #expect(out[2].isbn == nil)
        #expect(out[3].series == nil)
        #expect(out[0].series == "Ace SF")
    }

    @Test func imprintRunningNumberIsNotASeries() {
        #expect(MetadataLookup.parseSeriesString("Diogenes Taschenbuch ; 22953") == (nil, nil))
        #expect(MetadataLookup.parseSeriesString("Diogenes Taschenbuch 22953") == (nil, nil))
        #expect(MetadataLookup.parseSeriesString("Mistborn ; 2") == ("Mistborn", 2))
    }
}
