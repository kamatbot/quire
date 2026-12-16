// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import AVFoundation
import Foundation
import Testing
@testable import ReaderKit

@MainActor struct NaturalVoiceTests {
    @Test func speaksEnglishAndUntaggedOnly() {
        #expect(NaturalVoice.speaks("en"))
        #expect(NaturalVoice.speaks("en-GB"))
        #expect(NaturalVoice.speaks(nil))
        #expect(NaturalVoice.speaks(""))
        #expect(!NaturalVoice.speaks("fr"))
        #expect(!NaturalVoice.speaks("de-DE"))
    }

    @Test func voiceIdentifiers() {
        #expect(NaturalVoice.isNatural(NaturalVoice.femaleVoiceID))
        #expect(!NaturalVoice.isNatural("com.apple.voice.compact.en-US.Samantha"))
        #expect(!NaturalVoice.isNatural(nil))
        #expect(NaturalVoice.phononVoice(NaturalVoice.maleVoiceID) == "default")
        #expect(NaturalVoice.phononVoice(NaturalVoice.femaleVoiceID) == "Everly")
    }

    @Test func hashesAFile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("abc".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(try NaturalVoice.sha256(of: url) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    @Test func offerIsShownOnce() throws {
        let defaults = try #require(UserDefaults(suiteName: "NaturalVoiceTests-\(UUID().uuidString)"))
        let expected = !NaturalVoice.shared.isInstalled
        #expect(NaturalVoice.shouldOffer(defaults: defaults) == expected)
        NaturalVoice.markOffered(defaults: defaults)
        #expect(!NaturalVoice.shouldOffer(defaults: defaults))
    }

    @Test func standardVoicesPickByGenderAndLanguage() {
        for gender in [AVSpeechSynthesisVoiceGender.male, .female] {
            let v = ReadAloudController.bestVoice(gender, language: "en-US")
            #expect(v?.gender == gender)
            #expect(v?.language.hasPrefix("en") == true)
            #expect(v.map { !$0.identifier.contains("speech.synthesis") && !$0.identifier.contains("eloquence") } == true)
        }
        #expect(ReadAloudController.bestVoice(.male, language: "xx") == nil)
    }
}
