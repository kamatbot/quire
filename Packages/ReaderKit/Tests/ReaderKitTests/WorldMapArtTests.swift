// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Testing
@testable import ReaderKit

struct WorldMapArtTests {
    @Test func promptListsEveryPlaceAndKeepsLabelsInPlace() {
        let places = [MapPlace(name: "Port Vael", kind: "city", summary: "A busy harbour.", near: "", direction: ""),
                      MapPlace(name: "Old Hollow", kind: "ruins", summary: "A fallen keep.", near: "Port Vael", direction: "north")]
        let p = Companion.mapPrompt(title: "The Salt Road", places: places)
        for name in ["Port Vael", "city", "Old Hollow", "ruins", "The Salt Road"] { #expect(p.contains(name)) }
        #expect(p.contains("Lies north of Port Vael.") && p.contains("Spell every label exactly as given"))
        #expect(Companion.mapArtName(title: "T", places: places) == Companion.mapArtName(title: "T", places: places.reversed()))
    }
}
