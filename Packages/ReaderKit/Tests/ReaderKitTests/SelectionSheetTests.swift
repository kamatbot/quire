// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import Testing
@testable import ReaderKit

struct SelectionSheetTests {
    @Test func decodesSelectMessages() {
        let ok = #"{"type":"select","sel":{"text":" Mara ","start":"1/0:3","end":"1/0:7","context":"Hi. Mara sails."},"rect":{"x":1,"y":2,"w":30,"h":12}}"#
        #expect(SelectionEvent.decode(ok)?.text == "Mara")
        #expect(SelectionEvent.decode(#"{"type":"select","sel":null}"#) == nil)
        #expect(SelectionEvent.decode(#"{"type":"select","sel":{"text":"a","start":"0:0","end":"0:1"},"rect":{"x":null,"y":0,"w":0,"h":0}}"#) == nil)
        let big = String(repeating: "x", count: 50_000)
        let capped = SelectionEvent.decode(#"{"type":"select","sel":{"text":"\#(big)","start":"0:0","end":"0:1","context":"\#(big)"}}"#)
        #expect(capped?.text.count == SelectionEvent.maxText)
        #expect(capped?.context?.count == SelectionEvent.maxContext)
        #expect(SelectionEvent.decode(#"{"type":"select","sel":{"text":"a","start":"\#(big)","end":"0:1"}}"#) == nil)
    }

    @Test func cutsTheSentenceAroundTheSelection() {
        let context = "She left early. The old Teo sailed north at dawn! Nobody saw him go."
        let s = ReaderSelection(text: "Teo", start: "0:0", end: "0:1", context: context)
        #expect(s.sentence == "The old Teo sailed north at dawn!")
        #expect(ReaderSelection(text: "Teo", start: "0:0", end: "0:1", context: nil).sentence == "Teo")
        #expect(ReaderSelection(text: "Zed", start: "0:0", end: "0:1", context: context).sentence == "Zed")
    }
}
