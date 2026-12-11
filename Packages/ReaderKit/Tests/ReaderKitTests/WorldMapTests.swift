// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import ImageIO
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import ReaderKit

struct WorldMapTests {
    func place(_ name: String, _ kind: String = "town", near: String = "", _ direction: String = "") -> MapPlace {
        MapPlace(name: name, kind: kind, summary: "x", near: near, direction: direction)
    }

    @Test func positionsFollowDirectionsKeepApartAndAreDeterministic() {
        let places = [place("Aldor", "city"), place("Brae", near: "Aldor", "east"), place("Cask", near: "Aldor", "south"),
                      place("Dune", "desert", near: "Brae", "north"), place("Eld", "forest"), place("Fen", "swamp")]
        let seed = MapLayout.seed("book-1")
        let pos = MapLayout.positions(places, seed: seed)
        #expect(pos == MapLayout.positions(places, seed: seed))
        #expect(pos != MapLayout.positions(places, seed: MapLayout.seed("book-2")))
        #expect(pos["Brae"]!.x > pos["Aldor"]!.x)
        #expect(pos["Cask"]!.y > pos["Aldor"]!.y)
        #expect(pos["Dune"]!.y < pos["Brae"]!.y)
        for (_, p) in pos { #expect((0.1...0.9).contains(p.x) && (0.1...0.9).contains(p.y)) }
        let all = Array(pos.values)
        for i in all.indices { for j in all.indices where j > i { #expect(hypot(all[i].x - all[j].x, all[i].y - all[j].y) > 0.07) } }
    }

    @Test func cyclesAndUnknownAnchorsDoNotCrash() {
        let pos = MapLayout.positions([place("A", near: "B", "east"), place("B", near: "A", "west"), place("C", near: "Nowhere", "north")],
                                      seed: 1)
        #expect(pos.count == 3)
    }

    @Test func marchingSquaresMakesOneClosedPolygonPerBlob() {
        let w = 40, h = 30
        var field = [Double](repeating: 0, count: w * h)
        for j in 0..<h { for i in 0..<w {
            for c in [(10.0, 15.0), (30.0, 15.0)] { field[j * w + i] += exp(-(pow(Double(i) - c.0, 2) + pow(Double(j) - c.1, 2)) / 20) }
        } }
        let polys = MapLayout.marchingSquares(field, w: w, h: h, threshold: 0.5)
        #expect(polys.count == 2)
        for poly in polys {
            #expect(poly.count > 8)
            for i in poly.indices { // every step, including last → first, is one cell at most: the ring is closed
                let a = poly[i], b = poly[(i + 1) % poly.count]
                #expect(hypot(a.x - b.x, a.y - b.y) <= 1.5)
            }
        }
    }

    @Test func baseWorldIsDeterministicRichAndRiversReachWater() {
        let world = MapLayout.world(seed: MapLayout.seed("book-1"))
        let again = MapLayout.world(seed: MapLayout.seed("book-1"))
        #expect(world.height == again.height && world.peaks == again.peaks && world.rivers == again.rivers)
        #expect(world.height != MapLayout.world(seed: MapLayout.seed("book-2")).height)
        for name in ["book-1", "book-2", "book-3", "Dune", "x"] {
            let w = MapLayout.world(seed: MapLayout.seed(name))
            #expect((0.35...0.65).contains(w.landFraction))
            #expect(!w.peaks.isEmpty && !w.trees.isEmpty && w.rivers.count >= 3)
            for (k, river) in w.rivers.enumerated() {
                let end = river.last!
                #expect(w.joined[k] || w.isSea(end) || w.lakes.contains { MapLayout.dist($0.center, end) <= $0.rx * 1.05 })
            }
        }
    }

    @Test func riversBranchAndReliefHasSeaAndLandColours() throws {
        let world = MapLayout.world(seed: MapLayout.seed("book-1"))
        #expect(world.rivers.count >= 8 && world.joined.contains(true)) // some river is a tributary of another
        let relief = try #require(world.relief())
        #expect(relief.sea.width == 1200 && relief.land.height == 900)
        func pixel(_ img: CGImage, _ p: CGPoint) -> [Int] {
            var px = [UInt8](repeating: 0, count: 4)
            let x = Int((0.02 + 0.96 * p.x) * 1200), y = Int((0.02 + 0.96 * p.y) * 900)
            let ctx = CGContext(data: &px, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            ctx.draw(img, in: CGRect(x: -x, y: -(900 - 1 - y), width: 1200, height: 900))
            return px.prefix(3).map(Int.init)
        }
        let sea = (0..<world.land.count).first { !world.land[$0] && world.edge[$0] >= 12 }!
        let land = (0..<world.land.count).first { world.land[$0] && !world.mountain[$0] && world.edge[$0] >= 6 }!
        let a = pixel(relief.sea, BaseWorld.unit(sea)), b = pixel(relief.land, BaseWorld.unit(land))
        #expect(zip(a, b).map { abs($0 - $1) }.reduce(0, +) > 40)
    }

    @Test func placesSnapToTheirTerrain() {
        let places = [place("Aldor", "city"), place("Brae", near: "Aldor", "east"), place("Alps", "mountains", near: "Aldor", "north"),
                      place("Gloam", "forest", near: "Aldor", "west"), place("Deep Sea", "sea", near: "Aldor", "south"),
                      place("Ember", "river", near: "Brae", "south"), place("Mere", "lake", near: "Brae", "east")]
        let seed = MapLayout.seed("book")
        let world = MapLayout.world(seed: seed)
        let g = MapLayout.build(places, seed: seed, world: world)
        func cell(_ n: String) -> Int { BaseWorld.cell(g.positions[n]!) }
        #expect(world.mountain[cell("Alps")] && world.forest[cell("Gloam")])
        #expect(!world.land[cell("Deep Sea")])
        #expect(world.land[cell("Aldor")] && !world.mountain[cell("Aldor")])
        #expect(g.positions["Brae"]!.x > g.positions["Aldor"]!.x)
        #expect(g.roads.count == 1)
        #expect(MapLayout.build([], seed: seed, world: world).positions.isEmpty)
    }

    /// Renders the map; with QUIRE_MAP_PNG=<path> also writes the PNG (and `-empty.png` beside it) for a look.
    @MainActor @Test func rendersTheMap() throws {
        let places = [place("Aldor", "city"), place("Brae", near: "Aldor", "east"), place("Cask", "village", near: "Aldor", "south"),
                      place("Stonecrown", "mountains", near: "Aldor", "north"), place("Greywood", "forest", near: "Aldor", "west"),
                      place("The Sunless Sea", "sea", near: "Brae", "east"), place("Ember", "river", near: "Cask", "east"),
                      place("Hollow Keep", "castle", near: "Stonecrown", "east")]
        for (name, suffix) in [("render-book", ""), ("seed-two", "-seed2"), ("seed-three", "-seed3")] {
            let seed = MapLayout.seed(name)
            let world = MapLayout.world(seed: seed)
            let relief = try #require(world.relief())
            for (shown, tag) in suffix.isEmpty ? [(places, ""), ([], "-empty")] : [(places, suffix)] {
                let scene = MapScene(places: shown, geometry: MapLayout.build(shown, seed: seed, world: world), base: world, relief: relief, seed: seed,
                                     title: "The Test Book", typeface: .newYork, selected: nil)
                let renderer = ImageRenderer(content: Canvas { c, s in scene.draw(&c, size: s, zoom: 1, pan: .zero) }.frame(width: 1600, height: 1200))
                renderer.scale = 1
                let image = try #require(renderer.cgImage)
                #expect(image.width == 1600)
                if let path = ProcessInfo.processInfo.environment["QUIRE_MAP_PNG"] {
                    let url = URL(fileURLWithPath: tag.isEmpty ? path : path.replacingOccurrences(of: "-preview", with: "").replacingOccurrences(of: ".png", with: "\(tag).png"))
                    let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
                    CGImageDestinationAddImage(dest, image, nil)
                    #expect(CGImageDestinationFinalize(dest))
                }
            }
        }
    }
}
