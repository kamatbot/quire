// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import FoundationModels
import LibraryCore
import Testing
@testable import ReaderKit

struct CompanionTextTests {
    let chapters = [
        "Ch0 Mara sails north.\nThe harbor sleeps.",
        "Ch1 begins here. Mara meets Old Teo at the lighthouse. SECRET_AFTER the traitor is revealed.",
        "Ch2 SPOILER everything later.",
    ]

    @Test func readSoFarNeverIncludesTextAfterThePosition() {
        // Cut in the middle of chapter 1, before the marker.
        let cut = Double(chapters[1].range(of: "SECRET_AFTER")!.lowerBound.utf16Offset(in: chapters[1])) / Double(chapters[1].count)
        for p in stride(from: 0.0, through: cut, by: 0.01) {
            let read = ReadText.readSoFar(chapters: chapters, spine: 1, progression: p)
            #expect(read.count == 2)
            #expect(read[0] == chapters[0])
            #expect(chapters[1].hasPrefix(read[1]))
            #expect(Double(read[1].count) <= Double(chapters[1].count) * p)
            #expect(!read.joined().contains("SECRET_AFTER") && !read.joined().contains("SPOILER"))
            #expect(read[1].isEmpty || read[1].last!.isWhitespace || chapters[1].count == read[1].count
                    || chapters[1][read[1].endIndex].isWhitespace) // never half a word
        }
        #expect(ReadText.readSoFar(chapters: chapters, spine: 1, progression: 1) == Array(chapters.prefix(2)))
        #expect(ReadText.readSoFar(chapters: chapters, spine: 0, progression: 0) == [""])
        #expect(ReadText.readSoFar(chapters: chapters, spine: 1, progression: .nan) == [chapters[0], ""])
        #expect(ReadText.readSoFar(chapters: chapters, spine: 9, progression: 0.5) == chapters) // stale index: all, no crash
    }

    @Test func leftOffIsTheLastTwoSentencesRead() {
        let read = ["Ch0 Mara sails north.", "First one.  Second one. Third one?\nFourth \"one\" here.", ""]
        #expect(ReadText.leftOff(read) == "Third one? Fourth \"one\" here.") // trailing empty (nothing read yet) skipped
        #expect(ReadText.leftOff(read, count: 1) == "Fourth \"one\" here.")
        #expect(ReadText.leftOff(["Only one."]) == "Only one.")
        #expect(ReadText.leftOff(["Done here. Stopped mid"]) == "Done here. Stopped mid…") // cut at the reading position
        #expect(ReadText.leftOff([]).isEmpty && ReadText.leftOff(["", "  \n"]).isEmpty)
    }

    @Test func chunksRespectTheLimitAndBoundaries() {
        let para = (1...30).map { "Sentence number \($0) is here." }.joined(separator: " ")
        let text = ["Short one.", para, "Tail paragraph.", String(repeating: "x", count: 500)].joined(separator: "\n")
        let chunks = ReadText.chunk(text, maxChars: 200)
        #expect(chunks.allSatisfy { $0.count <= 200 })
        #expect(chunks.first == "Short one.") // the long paragraph doesn't fit after it
        #expect(chunks.contains { $0.hasPrefix("Sentence number 1 is here.") })
        #expect((1...30).allSatisfy { n in chunks.contains { $0.contains("Sentence number \(n) is here.") } }) // sentences stay whole
        #expect(chunks.joined(separator: " ").filter(\.isLetter) == text.filter(\.isLetter)) // nothing lost
    }

    @Test func passagesMatchQueryTermsWithinBudgetInReadingOrder() {
        let book = [
            "Teo keeps the lighthouse lamp.\nThe gulls cry over the water.",
            "Nobody speaks of the storm.\nThe lighthouse lamp went dark the night Teo's brother vanished.",
        ]
        let got = ReadText.passages(for: "Why did the lighthouse lamp go dark?", in: book, budget: 200, passageChars: 70)
        #expect(got == ["Teo keeps the lighthouse lamp.\nThe gulls cry over the water.", "The lighthouse lamp went dark the night Teo's brother vanished."])
        #expect(ReadText.passages(for: "Why did the lighthouse lamp go dark?", in: book, budget: 70, passageChars: 70)
                == ["The lighthouse lamp went dark the night Teo's brother vanished."])
        #expect(ReadText.passages(for: "what is the", in: book, budget: 500).isEmpty) // stopwords only
        #expect(ReadText.passages(for: "dragons", in: book, budget: 500).isEmpty)
    }

    @MainActor @Test func chipsRouteToTheirOwnFlowsAndVagueQuestionsFallBackToRecentText() {
        // The chips are nearly all stopwords, so as keyword questions they found nothing: each must route to its flow.
        #expect(ReadText.passages(for: "What just happened?", in: chapters, budget: 500).isEmpty)
        #expect(CompanionView.suggestions == ["What just happened?", "Recap this chapter"])
        #expect(CompanionView.suggestions.compactMap(CompanionModel.Suggestion.init(rawValue:)) == CompanionModel.Suggestion.allCases)
        #expect(CompanionModel.Suggestion(rawValue: "Who is Teo?") == nil) // typed questions go to Ask
        // Fallback / "what just happened" text: the latest read characters, last three chapters at most.
        #expect(ReadText.tail(chapters, chars: 17) == "everything later.")
        #expect(ReadText.tail(chapters, chars: 10_000) == chapters.joined(separator: "\n"))
        #expect(ReadText.tail(["Old.", "a", "b", "c"], chars: 10_000) == "a\nb\nc")
        #expect(ReadText.tail([], chars: 100).isEmpty && ReadText.tail(chapters, chars: -5).isEmpty)
        // hasStory counts letters only, up to 200.
        #expect(Companion.hasStory(String(repeating: "a ", count: 200)))
        #expect(!Companion.hasStory(String(repeating: "a", count: 199) + String(repeating: "1 .", count: 10_000)))
    }

    @Test func mentionsKeepFirstAndLatestWithinBudget() {
        let book = (0..<20).map { "Filler words here. Mention \($0) of Kael appears. More filler follows." }
        let got = ReadText.mentions(of: "kael", in: book, budget: 10_000, first: 2, last: 3, radius: 20)
        #expect(got.count == 5)
        #expect(got[0].contains("Mention 0") && got[1].contains("Mention 1"))
        #expect(got[2].contains("Mention 17") && got[4].contains("Mention 19"))
        let tight = ReadText.mentions(of: "Kael", in: book, budget: 150, first: 2, last: 3, radius: 20)
        #expect(tight.map(\.count).reduce(0, +) <= 150 && tight.first!.contains("Mention 0") && tight.last!.contains("Mention 19"))
        #expect(ReadText.mentions(of: "Nobody", in: book, budget: 500).isEmpty)
    }

    @Test func xRaySummaryKeepsOnlyTheFirstSentence() {
        #expect(Companion.firstSentence("Xu is the general's son, out for a rematch.} rimail: <summary> is a sentence")
                == "Xu is the general's son, out for a rematch.")
        #expect(Companion.firstSentence(" Dr. Vale runs the clinic in town. She hates rain. ") == "Dr. Vale runs the clinic in town.")
        #expect(Companion.firstSentence("Leads the guard <p>junk") == "Leads the guard")
    }

    @Test func staleXRayCacheIsCleanedOnRead() async throws {
        let cache = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let companion = Companion(bookId: "b", cacheRoot: cache)
        let dirty = XRayCard(name: "Xu", role: "Rival", summary: "Xu is the general's son, out for a rematch.} rimail: <summary>")
        try FileManager.default.createDirectory(at: companion.cacheDir, withIntermediateDirectories: true)
        try JSONEncoder().encode([dirty]).write(to: companion.cacheDir.appending(path: "xray-4.json"))
        #expect(await companion.cachedXRay(spine: 4)?.first?.summary == "Xu is the general's son, out for a rematch.")
    }

    @Test func portraitPromptHoldsLookAndRoleButNoName() {
        let p = Companion.portraitPrompt(look: "a tall woman with cropped silver hair", role: "Captain")
        #expect(p.contains("a tall woman with cropped silver hair") && p.contains("Captain") && p.contains("No text"))
        #expect(!p.contains("Vane"))
    }

    @Test func portraitsAreSavedPerNameReplacedAndEmptyOnesSkipped() async throws {
        let cache = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: cache) }
        let companion = Companion(bookId: "b", cacheRoot: cache)
        #expect(companion.portraitFile("Old Teo/../x", ext: "png").lastPathComponent == "portrait-Old_Teo____x.png")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let png = cache.appending(path: "new.png"), heic = cache.appending(path: "new.heic")
        try Data([1]).write(to: png)
        try Data([2]).write(to: heic)
        try await companion.savePortrait(from: png, name: "Mara")
        try await companion.savePortrait(from: heic, name: "Mara") // replaces the .png
        try Data().write(to: companion.portraitFile("Teo", ext: "jpg"))
        let found = await companion.portraits(["Mara", "Teo", "Nobody"])
        #expect(found.mapValues(\.lastPathComponent) == ["Mara": "portrait-Mara.heic"]) // /var vs /private/var paths differ
        #expect(!FileManager.default.fileExists(atPath: companion.portraitFile("Mara", ext: "png").path))
    }

    @Test func candidateNamesFindRecurringNamesNotSentenceStarts() {
        let text = """
            Chapter One
            Master Vaelen lit the lamp. The apprentice Kael watched him work.
            Suddenly the rain came. Kael ran down to Thornwick, where Master Vaelen waited.
            “Kael!” Vaelen called. The boy did not answer. Suddenly he was gone.
            Then Kael smiled at Master Vaelen. They walked to Thornwick together.
            Suddenly night fell over Thornwick. Wu Qiming arrived with Wu Qiming’s sister, and Kael bowed to Wu Qiming.
            The ELDERS met. The Elders said nothing. I waited. I’m here, I’m fine, I’m sure.
            """
        // Kael 5; Master Vaelen 3 + lone Vaelen 1; Thornwick 3; Wu Qiming 3 (possessive too). Not: Suddenly (only at
        // sentence starts), Then/The/They/I/Chapter (stopwords), I’m (contraction), Elders (1), ELDERS (all caps).
        #expect(ReadText.candidateNames(in: text) == ["Kael", "Master Vaelen", "Thornwick", "Wu Qiming"])
        #expect(ReadText.candidateNames(in: text, limit: 2) == ["Kael", "Master Vaelen"])
        #expect(ReadText.candidateNames(in: "the end. the end. the end.").isEmpty)
    }
}

struct CompanionThreadTests {
    @MainActor @Test func eachRunAppendsAnEntryAndEndsTheEarlierStream() {
        let m = CompanionModel()
        m.begin(.ask, "Who is Teo?")
        m.setText("Teo keeps the lamp.") // an entry that said nothing is dropped when the next run starts
        m.begin(.explain, "Explain", quote: "the lamp went dark")
        #expect(m.entries.count == 2) // append, not replace
        #expect(m.entries.map(\.kind) == [.ask, .explain] && m.entries[1].quote == "the lamp went dark")
        #expect(!m.entries[0].isStreaming && m.entries[1].isStreaming)
    }

    @MainActor @Test func entriesRecordWhereTheReaderWas() {
        #expect(CompanionModel.asOf(page: 42, progress: 0.5) == "as of page 42")
        #expect(CompanionModel.asOf(page: nil, progress: 0.123) == "as of 12%")
        #expect(CompanionModel.asOf(page: nil, progress: 7) == "as of 100%")
        let m = CompanionModel()
        #expect(m.begin(.catchUp, "Catch Me Up") == m.entries[0].id && m.entries[0].asOf == "as of 0%")
    }
}

struct CompanionSeriesTests {
    func book(_ id: String, _ series: String?, _ index: Double?, _ format: String = "epub", title: String? = nil) throws -> BookSummary {
        let json: [String: Any?] = ["id": id, "title": title ?? id, "authors": "A", "series": series, "seriesIndex": index, "format": format, "addedAt": 0, "fileSize": 0]
        return try JSONDecoder().decode(BookSummary.self, from: JSONSerialization.data(withJSONObject: json.compactMapValues { $0 }))
    }

    @Test func earlierVolumesAreOrderedExcludeCurrentAndOtherSeriesAndNameGaps() throws {
        let books = try [
            book("b5", "Saga", 5), book("cur", "Saga", 4), book("b3", "Saga", 3), book("b1", "Saga", 1),
            book("b1.5", "Saga", 1.5, title: "Novella"), book("x2", "Other", 2), book("pdf3", "Saga", 3, "pdf"),
            book("loose", "Saga", nil), book("dup4", "Saga", 4),
        ]
        let got = Companion.earlierVolumes(of: "cur", series: "Saga", index: 4, in: books)
        #expect(got.volumes.map(\.id) == ["b1", "b1.5", "b3"]) // in order; no current, later, other-series, PDF or unnumbered
        #expect(got.missing == [2])
        #expect(Companion.earlierVolumes(of: "b1", series: "Saga", index: 1, in: books).volumes.isEmpty) // first book: hidden
        #expect(Companion.earlierVolumes(of: "cur", series: "Saga", index: 2.5, in: books) == (try [book("b1", "Saga", 1), book("b1.5", "Saga", 1.5, title: "Novella")], [2]))
        #expect(CompanionModel.missingNote([]) == nil)
        #expect(CompanionModel.missingNote([2]) == "Book 2 isn't in your library, so the recap skips it.")
        #expect(CompanionModel.missingNote([2, 3, 5]) == "Books 2, 3, and 5 aren't in your library, so the recap skips them.")
    }

    @Test func readSoFarDropsContentsLinesNamingLaterChapters() {
        let book = ["Contents\nChapter I. The Cyclone\nChapter II. The Winged Monkeys\nThe Winged Monkeys came.",
                    "Chapter I\nThe Cyclone\nDorothy lived in Kansas.", "CHAPTER II\nThe Winged Monkeys\nThey flew."]
        let read = ReadText.readSoFar(chapters: book, spine: 1, progression: 1)
        #expect(read == ["Contents\nChapter I. The Cyclone\nThe Winged Monkeys came.", book[1]]) // prose line stays (> heading)
    }

    @Test func dropUnseenRemovesSentencesNamingWhatTheReaderHasNotMet() {
        let seen = ReadText.seenWords("Dorothy and the Scarecrow reach the Emerald City. The Lion is afraid. Oz waits.")
        let recap = "Dorothy's friends reach the Emerald City.\nThe Winged Monkeys carry her off. Oz is a Humbug! The Lion is afraid."
        #expect(ReadText.dropUnseen(recap, seen: seen) == "Dorothy's friends reach the Emerald City.\nThe Lion is afraid.")
        #expect(ReadText.dropUnseen("Then Glinda grants the wish.", seen: seen).isEmpty)
        #expect(ReadText.dropUnseen("Then Doro", seen: seen, complete: false) == "Then ") // half a word mid-stream waits
    }

    @Test func promptFencesPassagesAndEndsWithTheOneQuestion() {
        let p = Companion.prompt(passages: ["“Is the Wu in Wu Yuan the same as in Wu Sheng?” he asked.", "Wu Qiming nodded."],
                                 task: "Answer only this question: Who is Wu Qiming?")
        #expect(p.hasPrefix("<passages>\n<passage>\n“Is the Wu"))
        #expect(p.components(separatedBy: "<passage>\n").count == 3 && p.components(separatedBy: "\n</passage>").count == 3)
        #expect(p.hasSuffix("</passages>\n\nAnswer only this question: Who is Wu Qiming?"))
    }
}

/// Real on-device generations against a real EPUB. Skipped unless `QUIRE_COMPANION_EPUB` names a file:
/// `QUIRE_COMPANION_EPUB=/path/book.epub swift test --filter CompanionLiveTests`
@MainActor struct CompanionLiveTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["QUIRE_COMPANION_EPUB"] != nil))
    func storySoFarAskAndWhoIsOnARealBook() async throws {
        let env = ProcessInfo.processInfo.environment
        let epub = try EPUB(url: URL(filePath: env["QUIRE_COMPANION_EPUB"]!))
        // QUIRE_COMPANION_SPINE_LIMIT: treat only the first N spine items as the book (a novel-length slice of a serial).
        let limit = env["QUIRE_COMPANION_SPINE_LIMIT"].flatMap(Int.init) ?? .max
        let chapters = epub.manifest.spine.prefix(limit).map { (try? epub.data(forHref: $0.href)).map(EPUB.plainText(xhtml:)) ?? "" }
        let (spine, progression) = quarter(of: chapters, at: env["QUIRE_COMPANION_AT"].flatMap(Double.init) ?? 0.25)
        let total = chapters.map(\.count).reduce(0, +)
        let read = ReadText.readSoFar(chapters: chapters, spine: spine, progression: progression)
        let cache = URL.temporaryDirectory.appending(path: "companion-\(UUID().uuidString)")
        let companion = Companion(bookId: "live", cacheRoot: cache)
        print("book: \(chapters.count) spine items, \(total) chars; reading at spine \(spine) (\(Int(progression * 100))%), \(read.map(\.count).reduce(0, +)) chars read; context \(SystemLanguageModel.default.contextSize) tokens")

        var recap = ""
        for run in 1...2 {
            let start = ContinuousClock.now
            try await companion.storySoFar(read: read, labels: chapters.indices.map { "Chapter \($0 + 1)" },
                                           status: { print("  \(ContinuousClock.now - start): \($0)") },
                                           text: { recap = $0 })
            print("Story So Far run \(run): \(ContinuousClock.now - start)")
        }
        print("RECAP:\n\(recap)\n")
        #expect(!recap.isEmpty)

        var answer = ""
        let q = env["QUIRE_COMPANION_ASK"] ?? "Who is the main character and what do they want?"
        var start = ContinuousClock.now
        try await companion.answer(q, read: read, text: { answer = $0 })
        print("ASK (\(ContinuousClock.now - start)): \(q)\n\(answer)\n")

        var who = ""
        let name = env["QUIRE_COMPANION_WHO"] ?? "Yuan"
        start = ContinuousClock.now
        try await companion.whoIs(name, read: read, text: { who = $0 })
        print("WHO IS \(name) (\(ContinuousClock.now - start)):\n\(who)\n")
        try? FileManager.default.removeItem(at: cache)
    }

    /// `at` (default 25%) of the book by characters: (spine, progression). `QUIRE_COMPANION_AT=0.42` for Story so far.
    func quarter(of chapters: [String], at: Double = 0.25) -> (Int, Double) {
        let total = chapters.map(\.count).reduce(0, +), target = Int(Double(total) * at)
        var acc = 0, spine = 0
        while spine < chapters.count - 1, acc + chapters[spine].count < target { acc += chapters[spine].count; spine += 1 }
        return (spine, Double(target - acc) / Double(max(chapters[spine].count, 1)))
    }

    /// X-Ray a quarter of the way into the book, twice (second from cache), and Explain on a paragraph read last.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["QUIRE_COMPANION_EPUB"] != nil))
    func xRayAndExplainOnARealBook() async throws {
        let epub = try EPUB(url: URL(filePath: ProcessInfo.processInfo.environment["QUIRE_COMPANION_EPUB"]!))
        let chapters = epub.manifest.spine.map { (try? epub.data(forHref: $0.href)).map(EPUB.plainText(xhtml:)) ?? "" }
        let (spine, progression) = quarter(of: chapters)
        let read = ReadText.readSoFar(chapters: chapters, spine: spine, progression: progression)
        let cache = URL.temporaryDirectory.appending(path: "companion-\(UUID().uuidString)")
        let companion = Companion(bookId: "live", cacheRoot: cache)
        say("candidates: \(ReadText.candidateNames(in: read.joined(separator: "\n")))")
        var cards: [XRayCard] = []
        for run in 1...2 {
            cards = []
            let start = ContinuousClock.now
            try await companion.xRay(read: read, spine: spine, status: { say("  \(ContinuousClock.now - start): \($0)") }) {
                cards.append($0)
                say("  \(ContinuousClock.now - start): CARD \($0.name) [\($0.role)] \($0.summary)")
            }
            say("X-Ray run \(run): \(ContinuousClock.now - start), \(cards.count) cards")
        }
        #expect(!cards.isEmpty)
        let selection = read.joined(separator: "\n").split(separator: "\n").last { $0.count > 120 }.map(String.init) ?? ""
        var explained = ""
        let start = ContinuousClock.now
        try await companion.explain(selection, read: read, text: { explained = $0 })
        say("EXPLAIN (\(ContinuousClock.now - start)): \(selection.prefix(80))…\n\(explained)\n")
        try? FileManager.default.removeItem(at: cache)
    }

    /// Two short "volumes" cut from the EPUB (spine items 1–2 and 3–4), recapped twice (second run from cache).
    @Test(.enabled(if: ProcessInfo.processInfo.environment["QUIRE_COMPANION_EPUB"] != nil))
    func seriesRecapOfTwoShortVolumes() async throws {
        let epub = try EPUB(url: URL(filePath: ProcessInfo.processInfo.environment["QUIRE_COMPANION_EPUB"]!))
        let chapters = epub.manifest.spine.prefix(7).map { (try? epub.data(forHref: $0.href)).map(EPUB.plainText(xhtml:)) ?? "" }
        let volumes = [("Volume 1", Array(chapters[1...2])), ("Volume 2", Array(chapters[3...4]))]
        let cache = URL.temporaryDirectory.appending(path: "companion-\(UUID().uuidString)")
        say("volumes: \(volumes.map { $0.1.map(\.count).reduce(0, +) }) chars")
        var recap = ""
        for run in 1...2 {
            let start = ContinuousClock.now
            var books: [(title: String, summary: String)] = []
            for (k, v) in volumes.enumerated() {
                books.append((v.0, try await Companion(bookId: "vol\(k)", cacheRoot: cache).bookSummary(chapters: v.1, progress: {
                    say("  \(ContinuousClock.now - start): Reading \(v.0) (\(k + 1) of 2) · chapter \($0) of \($1)…")
                }, status: { _ in })))
            }
            say("  \(ContinuousClock.now - start): Connecting the books…")
            try await Companion(bookId: "current", cacheRoot: cache).seriesRecap(series: "Yuan's Ascension", books: books,
                                                                               status: { _ in }, text: { recap = $0 })
            say("Series recap run \(run): \(ContinuousClock.now - start)")
        }
        say("PREVIOUSLY:\n\(recap)\n")
        // The question that used to also answer a question asked inside the passages.
        var answer = ""
        let start = ContinuousClock.now
        try await Companion(bookId: "current", cacheRoot: cache).answer("Who is Wu Qiming?", read: Array(chapters[0...3]), text: { answer = $0 })
        say("ASK (\(ContinuousClock.now - start)): Who is Wu Qiming?\n\(answer)\n")
        #expect(!recap.isEmpty)
        try? FileManager.default.removeItem(at: cache)
    }
}

/// Unbuffered, so a long live run shows progress as it goes.
private func say(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }

struct AutoIntelligenceCacheTests {
    @Test func preparedRecapRoundTripsPerChapter() async throws {
        let cache = URL.temporaryDirectory.appending(path: "companion-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cache) }
        let companion = Companion(bookId: "auto", cacheRoot: cache)
        #expect(await companion.preparedRecap(spine: 3) == nil)
        await companion.savePreparedRecap(.init(text: "Mara sails north.", asOf: "as of page 4"), spine: 3)
        #expect(await companion.preparedRecap(spine: 3)?.text == "Mara sails north.")
        #expect(await companion.preparedRecap(spine: 3)?.asOf == "as of page 4")
        #expect(await companion.preparedRecap(spine: 4) == nil) // a later chapter needs its own pass
        #expect(await !companion.hasMap(spine: 3))
    }
}

struct XRaySeedingTests {
    @Test func newChapterAsksOnlyAboutNewOrRecentlyMentionedNames() async throws {
        let cache = URL.temporaryDirectory.appending(path: "companion-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cache) }
        let companion = Companion(bookId: "seed", cacheRoot: cache)
        let cards = ["Kael", "Mara", "Teo"].map { XRayCard(name: $0, role: "Ally", summary: "\($0) helps.") }
        try FileManager.default.createDirectory(at: companion.cacheDir, withIntermediateDirectories: true)
        try JSONEncoder().encode(cards).write(to: companion.cacheDir.appending(path: "xray-3.json"))
        // A half-done pass for spine 5 is not a finished one.
        try JSONEncoder().encode(Companion.XRayProgress(cards: cards, done: ["Kael"])).write(to: companion.cacheDir.appending(path: "xray-5.partial.json"))
        #expect(await companion.cachedXRay(spine: 5) == nil)

        // Chapters 0-3 mention Kael and Teo; Mara appears again in chapter 4; Wu is new in chapter 5.
        let read = ["Kael met Teo.", "Kael", "Teo", "Kael and Teo", "Mara came back.", "Wu arrived."]
        let candidates = ["Kael", "Mara", "Teo", "Wu"]
        let seed = try #require(await companion.cachedXRay(spine: 3))
        #expect(Companion.xRayPlan(candidates: candidates, seed: (3, seed), read: read) == ["Mara", "Wu"]) // Kael and Teo carry over
        #expect(Companion.xRayPlan(candidates: candidates, seed: nil, read: read) == candidates)
        #expect(seed == cards)
    }
}
