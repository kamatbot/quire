// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import CoreGraphics
import Testing
@testable import ReaderKit

@Suite struct CastTests {
    /// A cream 900×600 sheet with six dark squares on gutters: the panels come back as exactly those squares, in reading order.
    @Test func panelsAreCutAlongTheGutters() throws {
        let ctx = try #require(CGContext(data: nil, width: 900, height: 600, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.setFillColor(red: 0.96, green: 0.93, blue: 0.86, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 900, height: 600))
        var expected: [CGRect] = []
        for row in 0..<2 { for col in 0..<3 {
            let top = CGRect(x: 20 + col * 290, y: 20 + row * 290, width: 270, height: 270) // top-left origin
            expected.append(top)
            ctx.setFillColor(red: 0.2 + Double(col) * 0.1, green: 0.3, blue: 0.25, alpha: 1)
            ctx.fill(CGRect(x: top.minX, y: 600 - top.maxY, width: top.width, height: top.height)) // context is bottom-left
        } }
        let panels = Companion.castPanels(try #require(ctx.makeImage()))
        #expect(panels == expected)
    }

    /// No gutters to find: an even 3×2 grid.
    @Test func plainImageFallsBackToEvenGrid() throws {
        let ctx = try #require(CGContext(data: nil, width: 600, height: 400, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.setFillColor(red: 0.1, green: 0.2, blue: 0.3, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 600, height: 400))
        let panels = Companion.castPanels(try #require(ctx.makeImage()))
        #expect(panels.count == 6 && panels[0].minX == 18 && panels[5].minX > 400 && panels[5].minY > 200)
    }

    @Test func promptHoldsEveryLookAndBlanksTheRest() {
        let p = Companion.castPrompt([("Captain", "A tall woman with cropped silver hair."), ("Fisherman", "An old man with a white beard.")])
        #expect(p.contains("Panel 1 (Captain): A tall woman") && p.contains("Panel 2 (Fisherman)") && p.contains("Panel 6: leave it completely blank"))
    }

    @Test func looksSearchBySurname() {
        #expect(Companion.lookName("Captain Vane") == "Vane")
        #expect(Companion.lookName("Teo") == "Teo")
        #expect(Companion.lookName("Mara's father") == "Mara's father")
    }

    @Test func placesStayOutOfTheCast() {
        #expect(Companion.isPerson(XRayCard(name: "Teo", role: "Fisherman", summary: "")))
        #expect(!Companion.isPerson(XRayCard(name: "Hollow Isles", role: "Place", summary: "")))
    }
}
