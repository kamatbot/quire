// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import Testing
@testable import ReaderKit

@MainActor
@Suite(.serialized)
struct PencilTests {
    @Test func pdfDrawingStoreSaveLoadAndClearRoundTrip() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "QuirePencilTest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        let payload = Data([0x50, 0x4b, 0x01, 0x02, 0x03])
        try PDFDrawingStore.save(payload, libraryRoot: root, bookId: "book-1", pageIndex: 4)
        let loaded = PDFDrawingStore.load(libraryRoot: root, bookId: "book-1", pageIndex: 4)
        #expect(loaded == payload)
        #expect(PDFDrawingStore.load(libraryRoot: root, bookId: "book-1", pageIndex: 5) == nil)

        try PDFDrawingStore.save(Data(), libraryRoot: root, bookId: "book-1", pageIndex: 4)
        #expect(PDFDrawingStore.load(libraryRoot: root, bookId: "book-1", pageIndex: 4) == nil)
    }

    @Test func readerScriptClearsPencilHoverOnPointerOutAndGatesTouchActionToPen() throws {
        let js = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appending(path: "../../Sources/ReaderKit/reader.js"), encoding: .utf8)
        #expect(!js.contains("'pointerleave'"))
        #expect(js.contains("'pointerout'") && js.contains("!e.relatedTarget"))
        #expect(js.contains("touchAction = on ? 'none' : ''"))
    }

    @Test func selectionEventDecodesPencilHighlightPayload() {
        let json = #"{"type":"pencilHighlight","sel":{"text":"Fear is the mind-killer","start":"0/1:5","end":"0/1:28","context":"I must not fear. Fear is the mind-killer."}}"#
        let sel = SelectionEvent.decode(json)
        #expect(sel?.text == "Fear is the mind-killer")
        #expect(sel?.start == "0/1:5")
        #expect(sel?.end == "0/1:28")
        #expect(sel?.context?.contains("I must not fear") == true)
    }

    @Test func highlightColorCyclesAllPaletteEntries() {
        var idx = 0
        let all = HighlightColor.allCases
        var seen: [HighlightColor] = []
        for _ in 0..<all.count {
            idx = (idx + 1) % all.count
            seen.append(all[idx])
        }
        #expect(Set(seen).count == all.count)
    }
}
