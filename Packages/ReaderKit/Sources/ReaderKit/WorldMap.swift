// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import ImageIO
import SwiftUI

// MARK: - Layout (pure)

/// Deterministic randomness: the same book always draws the same world.
struct SeededRNG: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 { // SplitMix64
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// Where the named places stand, and the roads between settlements, in the unit square (y down = south).
struct MapGeometry {
    var positions: [String: CGPoint] = [:]
    var roads: [[CGPoint]] = []
}

enum MapLayout {
    /// FNV-1a, because `hashValue` changes on every launch.
    static func seed(_ s: String) -> UInt64 {
        var h: UInt64 = 0xCBF2_9CE4_8422_2325
        for b in s.utf8 { h = (h ^ UInt64(b)) &* 0x0000_0100_0000_01B3 }
        return h
    }

    static let spacing = 0.08, reach = 0.18

    /// Where each place sits in the unit square: anchored places at their `near` + direction, the rest on a
    /// golden-angle spiral, then pushed apart (never closer than `spacing`) while keeping the directions true.
    static func positions(_ input: [MapPlace], seed: UInt64) -> [String: CGPoint] {
        var seen = Set<String>()
        let places = input.filter { seen.insert($0.name).inserted }
        var rng = SeededRNG(state: seed)
        let names = Set(places.map(\.name))
        var parent: [String: String] = [:]
        for p in places where p.near != p.name && names.contains(p.near) && MapPlace.directions[p.direction] != nil { parent[p.name] = p.near }
        for p in places { // a cycle is cut where it closes: that place becomes unanchored
            var visited: Set<String> = [p.name], cur = p.name
            while let up = parent[cur] {
                if visited.contains(up) { parent[cur] = nil; break }
                visited.insert(up); cur = up
            }
        }
        var pos: [String: CGPoint] = [:]
        var order: [MapPlace] = []
        var k = 0
        for p in places where parent[p.name] == nil {
            let a = Double(k) * 2.399_963, r = 0.1 * Double(k).squareRoot()
            pos[p.name] = CGPoint(x: 0.5 + r * cos(a), y: 0.5 + r * sin(a))
            order.append(p); k += 1
        }
        var left = places.filter { parent[$0.name] != nil }
        while !left.isEmpty {
            for p in left where pos[p.near] != nil {
                let a = pos[p.near]!, d = MapPlace.directions[p.direction]!
                pos[p.name] = CGPoint(x: a.x + d.dx * reach + .random(in: -0.03...0.03, using: &rng),
                                      y: a.y + d.dy * reach + .random(in: -0.03...0.03, using: &rng))
                order.append(p)
            }
            left.removeAll { pos[$0.name] != nil }
        }
        // Fit into [0.1, 0.9] (shrinking if too wide, growing a little if tiny), centred.
        if let minX = pos.values.map(\.x).min(), let maxX = pos.values.map(\.x).max(),
           let minY = pos.values.map(\.y).min(), let maxY = pos.values.map(\.y).max() {
            let extent = max(maxX - minX, maxY - minY)
            let s = extent > 0 ? min(0.8 / extent, 1.5) : 1
            for (n, p) in pos { pos[n] = CGPoint(x: 0.5 + (p.x - (minX + maxX) / 2) * s, y: 0.5 + (p.y - (minY + maxY) / 2) * s) }
        }
        let ids = order.map(\.name)
        for _ in 0..<60 {
            for i in ids.indices {
                for j in ids.indices where j > i {
                    let a = pos[ids[i]]!, b = pos[ids[j]]!
                    var dx = b.x - a.x, dy = b.y - a.y
                    let d = hypot(dx, dy)
                    guard d < spacing else { continue }
                    if d < 1e-6 { let t = Double.random(in: 0..<(2 * .pi), using: &rng); dx = cos(t); dy = sin(t) } else { dx /= d; dy /= d }
                    let push = (spacing - d) / 2 + 0.002
                    pos[ids[i]] = CGPoint(x: a.x - dx * push, y: a.y - dy * push)
                    pos[ids[j]] = CGPoint(x: b.x + dx * push, y: b.y + dy * push)
                }
            }
            for p in order { // keep each place within 45° of its direction from its anchor
                guard let up = parent[p.name], let a = pos[up], let d = MapPlace.directions[p.direction], let q = pos[p.name] else { continue }
                let vx = q.x - a.x, vy = q.y - a.y, len = hypot(vx, vy)
                if len < 0.1 || (vx * d.dx + vy * d.dy) < 0.7 * len {
                    let l = max(0.1, len)
                    pos[p.name] = CGPoint(x: a.x + d.dx * l, y: a.y + d.dy * l)
                }
            }
            for (n, p) in pos { pos[n] = CGPoint(x: min(max(p.x, 0.1), 0.9), y: min(max(p.y, 0.1), 0.9)) }
        }
        return pos
    }

    // MARK: Terrain and snapping

    static func world(seed: UInt64) -> BaseWorld { BaseWorld(seed: seed) }

    /// Distance in map-width units (the unit square is 4:3, so y counts for 3/4).
    static func dist(_ a: CGPoint, _ b: CGPoint) -> Double { hypot(a.x - b.x, (a.y - b.y) * 0.75) }

    static func noise(_ x: Double, _ y: Double, seed: UInt64) -> Double {
        func lattice(_ i: Int, _ j: Int) -> Double {
            var h = seed ^ (UInt64(bitPattern: Int64(i)) &* 0x9E37_79B9_7F4A_7C15) ^ (UInt64(bitPattern: Int64(j)) &* 0xC2B2_AE3D_27D4_EB4F)
            h ^= h >> 31; h = h &* 0xD6E8_FEB8_6659_FD93; h ^= h >> 32
            return Double(h & 0xFFFFFF) / Double(0xFFFFFF)
        }
        let i = Int(x.rounded(.down)), j = Int(y.rounded(.down))
        let fx = x - Double(i), fy = y - Double(j)
        let u = fx * fx * (3 - 2 * fx), v = fy * fy * (3 - 2 * fy)
        let top = lattice(i, j) * (1 - u) + lattice(i + 1, j) * u, bottom = lattice(i, j + 1) * (1 - u) + lattice(i + 1, j + 1) * u
        return top * (1 - v) + bottom * v - 0.5
    }

    /// Fits the relative layout onto the base world's main continent, then snaps each place to the nearest spot of its
    /// terrain class (anchors first, so a place keeps its direction from the place it is near), plus the roads.
    static func build(_ places: [MapPlace], seed: UInt64, world: BaseWorld) -> MapGeometry {
        var g = MapGeometry()
        let rel = positions(places, seed: seed)
        guard !rel.isEmpty else { return g }
        let byName = Dictionary(places.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        let xs = rel.values.map(\.x), ys = rel.values.map(\.y)
        let (minX, maxX, minY, maxY) = (xs.min()!, xs.max()!, ys.min()!, ys.max()!)
        let s = min(world.mainBox.width * 0.8 / max(maxX - minX, 0.05), world.mainBox.height * 0.8 / max(maxY - minY, 0.05), 2.5)
        func fit(_ p: CGPoint) -> CGPoint {
            CGPoint(x: world.mainCenter.x + (p.x - (minX + maxX) / 2) * s, y: world.mainCenter.y + (p.y - (minY + maxY) / 2) * s)
        }
        func depth(_ p: MapPlace) -> Int {
            var d = 0, cur = p
            while d < 20, cur.near != cur.name, MapPlace.directions[cur.direction] != nil, let up = byName[cur.near] { d += 1; cur = up }
            return d
        }
        let ordered = byName.values.filter { rel[$0.name] != nil }.sorted { (depth($0), $0.name) < (depth($1), $1.name) }
        let terrainKinds: Set<String> = ["mountain", "mountains", "forest", "sea", "island", "lake", "river", "region", "plains", "desert", "swamp"]
        var pos: [String: CGPoint] = [:]
        for p in ordered {
            let target = fit(rel[p.name]!)
            let parent = p.near != p.name ? pos[p.near] : nil, dir = MapPlace.directions[p.direction]
            let wants = !terrainKinds.contains(p.kind)
            func score(_ q: CGPoint) -> Double {
                var v = dist(q, target)
                if let a = parent, let d = dir, (q.x - a.x) * d.dx + (q.y - a.y) * d.dy <= 0 { v += 0.5 } // keep the direction true
                if wants, world.wet[BaseWorld.cell(q)] { v -= 0.03 } // settlements like rivers and coasts
                return v
            }
            let spots = world.spots(for: p.kind)
            let free = spots.filter { q in pos.values.allSatisfy { dist($0, q) >= 0.06 } }
            pos[p.name] = (free.isEmpty ? spots : free).min { score($0) < score($1) } ?? target
        }
        g.positions = pos
        for p in ordered {
            var rng = SeededRNG(state: seed ^ self.seed(p.name))
            if settlements.contains(p.kind), p.near != p.name, let q = pos[p.near], let anchor = byName[p.near], settlements.contains(anchor.kind) {
                g.roads.append(wobble(q, pos[p.name]!, amount: 0.012, steps: 8, rng: &rng))
            }
        }
        return g
    }

    static let settlements: Set<String> = ["city", "town", "village", "castle", "fortress"]

    private static func wobble(_ a: CGPoint, _ b: CGPoint, amount: Double, steps: Int, rng: inout SeededRNG) -> [CGPoint] {
        let dx = b.x - a.x, dy = b.y - a.y, len = max(hypot(dx, dy), 1e-6)
        let nx = -dy / len, ny = dx / len, bend = Double.random(in: -1...1, using: &rng) * amount
        return (0...steps).map { i in
            let t = Double(i) / Double(steps), edge = i == 0 || i == steps ? 0 : 1.0
            let o = (sin(t * .pi) * bend + Double.random(in: -0.15...0.15, using: &rng) * amount) * edge
            return CGPoint(x: a.x + dx * t + nx * o, y: a.y + dy * t + ny * o)
        }
    }

    /// Corner cutting on an open polyline: the ends stay put.
    static func chaikinOpen(_ pts: [CGPoint]) -> [CGPoint] {
        guard pts.count > 2 else { return pts }
        var out = [pts[0]]
        for i in 0..<(pts.count - 1) {
            let a = pts[i], b = pts[i + 1]
            out.append(CGPoint(x: 0.75 * a.x + 0.25 * b.x, y: 0.75 * a.y + 0.25 * b.y))
            out.append(CGPoint(x: 0.25 * a.x + 0.75 * b.x, y: 0.25 * a.y + 0.75 * b.y))
        }
        return out + [pts[pts.count - 1]]
    }

    /// Corner cutting on a closed polygon: each pass rounds the corners.
    static func chaikin(_ pts: [CGPoint]) -> [CGPoint] {
        guard pts.count > 2 else { return pts }
        return pts.indices.flatMap { i -> [CGPoint] in
            let a = pts[i], b = pts[(i + 1) % pts.count]
            return [CGPoint(x: 0.75 * a.x + 0.25 * b.x, y: 0.75 * a.y + 0.25 * b.y),
                    CGPoint(x: 0.25 * a.x + 0.75 * b.x, y: 0.25 * a.y + 0.75 * b.y)]
        }
    }

    /// Contours of `field` (row-major, `w`×`h`) at `threshold` as closed polygons in grid coordinates (the closing
    /// point isn't repeated). Where the field is at or above the threshold is inside.
    static func marchingSquares(_ field: [Double], w: Int, h: Int, threshold t: Double) -> [[CGPoint]] {
        // An edge point is keyed by its edge: horizontal (i,j)-(i+1,j) = (j*w+i)*2, vertical (i,j)-(i,j+1) = (j*w+i)*2+1.
        var points: [Int: CGPoint] = [:]
        func edge(_ i0: Int, _ j0: Int, _ i1: Int, _ j1: Int) -> Int {
            let key = (j0 * w + i0) * 2 + (j0 == j1 ? 0 : 1)
            if points[key] == nil {
                let v0 = field[j0 * w + i0], v1 = field[j1 * w + i1]
                let f = v1 == v0 ? 0.5 : (t - v0) / (v1 - v0)
                points[key] = CGPoint(x: Double(i0) + Double(i1 - i0) * f, y: Double(j0) + Double(j1 - j0) * f)
            }
            return key
        }
        var segments: [(Int, Int)] = []
        for j in 0..<(h - 1) {
            for i in 0..<(w - 1) {
                let a = field[j * w + i], b = field[j * w + i + 1], c = field[(j + 1) * w + i + 1], d = field[(j + 1) * w + i]
                let code = (a >= t ? 1 : 0) | (b >= t ? 2 : 0) | (c >= t ? 4 : 0) | (d >= t ? 8 : 0)
                guard code != 0, code != 15 else { continue }
                func top() -> Int { edge(i, j, i + 1, j) }
                func right() -> Int { edge(i + 1, j, i + 1, j + 1) }
                func bottom() -> Int { edge(i, j + 1, i + 1, j + 1) }
                func left() -> Int { edge(i, j, i, j + 1) }
                let centreInside = (a + b + c + d) / 4 >= t
                switch code {
                case 1, 14: segments.append((left(), top()))
                case 2, 13: segments.append((top(), right()))
                case 3, 12: segments.append((left(), right()))
                case 4, 11: segments.append((right(), bottom()))
                case 6, 9: segments.append((top(), bottom()))
                case 7, 8: segments.append((bottom(), left()))
                case 5: // TL and BR inside
                    if centreInside { segments += [(top(), right()), (bottom(), left())] } else { segments += [(left(), top()), (right(), bottom())] }
                default: // 10: TR and BL inside
                    if centreInside { segments += [(left(), top()), (right(), bottom())] } else { segments += [(top(), right()), (bottom(), left())] }
                }
            }
        }
        var at: [Int: [Int]] = [:]
        for (n, s) in segments.enumerated() { at[s.0, default: []].append(n); at[s.1, default: []].append(n) }
        var used = Set<Int>(), polygons: [[CGPoint]] = []
        for start in segments.indices where !used.contains(start) {
            used.insert(start)
            let first = segments[start].0
            var cur = segments[start].1
            var ring = [points[first]!]
            while cur != first {
                ring.append(points[cur]!)
                guard let n = at[cur]?.first(where: { !used.contains($0) }) else { break }
                used.insert(n)
                cur = segments[n].0 == cur ? segments[n].1 : segments[n].0
            }
            if ring.count > 2 { polygons.append(ring) }
        }
        return polygons
    }
}

// MARK: - Base world

/// The rich fantasy map every book starts from: land, mountains, forests, rivers, lakes and sea decoration, all
/// deterministic per seed. The model's named places go on top of it. Paths live in the unit square; glyph offsets go
/// through `pt` so they stay round on the 4:3 map.
struct BaseWorld {
    struct Lake { var center: CGPoint; var rx: Double }
    struct Peak { var p: CGPoint; var wd: Double; var ht: Double; var jx: Double }

    static let w = 192, h = 144, stretch = 4.0 / 3

    var seed: UInt64 = 0
    var height: [Double] = [], moist: [Double] = []
    var hiCut = 0.0, topCut = 0.0, moistCut = 0.0 // height / moisture thresholds the relief colours by
    var sea = 0.0
    var land: [Bool] = [], mountain: [Bool] = [], forest: [Bool] = [], wet: [Bool] = []
    /// Cells to the nearest cell across the coast: depth inland for land, distance offshore for water.
    var edge: [Int] = []
    var component: [Int] = [], componentSize: [Int] = []
    var main = 0
    var mainCenter = CGPoint(x: 0.5, y: 0.5), mainBox = CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8)
    var rivers: [[CGPoint]] = [], joined: [Bool] = [], lakes: [Lake] = [], peakList: [Peak] = [], trees: [CGPoint] = []
    var coast = Path(), ripples: [Path] = []
    var peakBody = Path(), peakShade = Path(), peakHatch = Path(), hills = Path()
    var treeFill = Path(), treeInk = Path(), riverFill = Path(), lakePath = Path()
    var seaInk = Path(), shipFill = Path()

    var peaks: [CGPoint] { peakList.map(\.p) }
    var landFraction: Double { Double(land.filter { $0 }.count) / Double(max(land.count, 1)) }
    func isSea(_ p: CGPoint) -> Bool { !land[Self.cell(p)] }

    static func unit(_ i: Int) -> CGPoint { CGPoint(x: Double(i % w) / Double(w - 1), y: Double(i / w) / Double(h - 1)) }
    static func cell(_ p: CGPoint) -> Int {
        let i = min(max(Int((p.x * Double(w - 1)).rounded()), 0), w - 1), j = min(max(Int((p.y * Double(h - 1)).rounded()), 0), h - 1)
        return j * w + i
    }
    static func moisture(_ p: CGPoint, seed: UInt64) -> Double {
        MapLayout.noise(p.x * 5 + 3, p.y * 3.75 + 7, seed: seed ^ 0x99) + 0.5 * MapLayout.noise(p.x * 12, p.y * 9, seed: seed ^ 0x5A)
    }
    /// One peak as closed body, shaded right flank and hatching (unit space).
    static func shapes(_ k: Peak) -> (body: Path, shade: Path, hatch: Path, cap: Path) {
        let apex = pt(k.p, k.jx, -k.ht), l = pt(k.p, -k.wd / 2, 0), r = pt(k.p, k.wd / 2, 0), m = pt(k.p, k.wd * 0.05, 0)
        var body = Path(), shade = Path(), hatch = Path(), cap = Path()
        func lerp(_ a: CGPoint, _ b: CGPoint, _ t: Double) -> CGPoint { CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t) }
        cap.addLines([apex, lerp(apex, l, 0.34), lerp(apex, m, 0.3), lerp(apex, r, 0.34)]); cap.closeSubpath()
        body.addLines([l, apex, r]); body.closeSubpath()
        shade.addLines([apex, r, m]); shade.closeSubpath()
        for t in [0.3, 0.55, 0.8] {
            hatch.move(to: CGPoint(x: apex.x + (m.x - apex.x) * t, y: apex.y + (m.y - apex.y) * t))
            hatch.addLine(to: CGPoint(x: apex.x + (r.x - apex.x) * t, y: apex.y + (r.y - apex.y) * t))
        }
        return (body, shade, hatch, cap)
    }
    static func pt(_ c: CGPoint, _ dx: Double, _ dy: Double) -> CGPoint { CGPoint(x: c.x + dx, y: c.y + dy * stretch) }

    /// Every spot a place of `kind` may stand on (unit coordinates).
    func spots(for kind: String) -> [CGPoint] {
        func cells(_ keep: (Int) -> Bool) -> [CGPoint] { (0..<land.count).filter(keep).map(Self.unit) }
        var s: [CGPoint]
        switch kind {
        case "mountain", "mountains": s = cells { mountain[$0] }
        case "forest": s = cells { forest[$0] }
        case "sea": s = cells { !land[$0] && edge[$0] >= 12 }
        case "island": s = cells { land[$0] && component[$0] != main }
        case "lake": s = lakes.map(\.center)
        case "river": s = rivers.flatMap { $0 }
        case "region", "plains", "desert", "swamp": s = cells { land[$0] && !mountain[$0] && edge[$0] >= 4 }
        default: s = cells { land[$0] && !mountain[$0] && edge[$0] >= 3 }
        }
        if s.isEmpty { s = kind == "sea" || kind == "island" ? cells { !land[$0] && edge[$0] >= 3 } : cells { land[$0] && edge[$0] >= 3 } }
        let m = kind == "sea" ? 0.15 : 0.05 // labels need room: stay off the map edge
        let inner = s.filter { (m...(1 - m)).contains($0.x) && (m...(1 - m)).contains($0.y) }
        if !inner.isEmpty { s = inner }
        if kind != "lake", kind != "river", kind != "sea", kind != "island" { // keep clear of lakes
            let dry = s.filter { p in lakes.allSatisfy { MapLayout.dist($0.center, p) > $0.rx * 1.4 } }
            if !dry.isEmpty { s = dry }
        }
        return s.isEmpty ? cells { _ in true } : s
    }

    init(seed: UInt64) {
        var rng = SeededRNG(state: seed ^ 0xB45E_0001)
        let w = Self.w, h = Self.h, n = w * h
        func rnd(_ lo: Double, _ hi: Double) -> Double { .random(in: lo...hi, using: &rng) }
        func quantile(_ a: [Double], _ q: Double) -> Double { a.isEmpty ? 0 : a.sorted()[min(a.count - 1, Int(Double(a.count) * q))] }
        func nb4(_ i: Int) -> [Int] {
            var r: [Int] = []
            if i % w > 0 { r.append(i - 1) }; if i % w < w - 1 { r.append(i + 1) }
            if i >= w { r.append(i - w) }; if i < n - w { r.append(i + w) }
            return r
        }

        // Height: a dominant continent core, a secondary landmass, a few island cores, fbm noise, ocean under the
        // cartouche (top left) and compass (bottom right), and a fall-off to sea at the edges.
        self.seed = seed
        let c0 = CGPoint(x: rnd(0.3, 0.55), y: rnd(0.45, 0.6))
        let c1 = c0.x < 0.5 ? CGPoint(x: rnd(0.8, 0.92), y: rnd(0.2, 0.6)) : CGPoint(x: rnd(0.08, 0.2), y: rnd(0.45, 0.8))
        var cores: [(CGPoint, Double, Double)] = [(c0, rnd(0.14, 0.18), 0.6), (c1, rnd(0.1, 0.14), 0.5)]
        for _ in 0..<3 { cores.append((CGPoint(x: rnd(0.1, 0.9), y: rnd(0.2, 0.85)), rnd(0.03, 0.06), 0.8)) }
        for _ in 0..<2 { // archipelagos: a chain of small cores along a seeded line
            let s0 = CGPoint(x: rnd(0.12, 0.88), y: rnd(0.2, 0.85)), a = rnd(0, .pi)
            for j in 0..<Int(rnd(4, 7.99)) {
                let d = Double(j) * 0.055
                cores.append((CGPoint(x: min(max(s0.x + cos(a) * d + rnd(-0.012, 0.012), 0.08), 0.92),
                                      y: min(max(s0.y + sin(a) * d * Self.stretch + rnd(-0.015, 0.015), 0.08), 0.92)), rnd(0.02, 0.032), 1.4))
            }
        }
        var bays: [(CGPoint, Double)] = [] // large bays carved inward from the map edge
        for side in [0, 1, 2].shuffled(using: &rng).prefix(2) {
            let at = side == 0 ? CGPoint(x: rnd(0.25, 0.7), y: 1) : side == 1 ? CGPoint(x: 1, y: rnd(0.3, 0.75)) : CGPoint(x: 0, y: rnd(0.4, 0.8))
            bays.append((at, rnd(0.07, 0.1)))
        }
        func smooth(_ t: Double) -> Double { let c = min(max(t, 0), 1); return c * c * (3 - 2 * c) }
        func shelf(_ x: Double, _ y: Double, _ x0: Double, _ x1: Double, _ y0: Double, _ y1: Double) -> Double {
            smooth(1 - hypot(max(x0 - x, 0, x - x1), max(y0 - y, 0, y - y1) * 0.75) / 0.1)
        }
        let base: [Double] = (0..<n).map { i in
            let p = Self.unit(i)
            var v = cores.reduce(0.0) { $0 + $1.2 * exp(-pow(MapLayout.dist(p, $1.0), 2) / (2 * $1.1 * $1.1)) }
            for b in bays { v -= 1.8 * exp(-pow(MapLayout.dist(p, b.0), 2) / (2 * b.1 * b.1)) }
            var f = 0.0, a = 1.0, q = 3.0
            for o in 0..<5 { f += a * MapLayout.noise(p.x * q, p.y * 0.75 * q, seed: seed ^ (UInt64(o) &* 0x1234_5679)); a *= 0.7; q *= 2 }
            v += 1.7 * f
            // Elliptical fall-off, warped by low noise so the coast wanders instead of tracing the frame.
            let wx = p.x + 0.34 * MapLayout.noise(p.x * 2.2, p.y * 2.2, seed: seed ^ 0xA11C)
            let wy = p.y + 0.34 * MapLayout.noise(p.x * 2.2 + 7, p.y * 2.2 + 3, seed: seed ^ 0xB22D)
            let d = hypot((wx - 0.5) / 0.58, (wy - 0.52) / 0.56)
            let e = min(p.x, 1 - p.x, p.y, 1 - p.y)
            v -= 0.8 * smooth((d - 0.6) / 0.7) + 3 * (1 - smooth(e / 0.07))
            v -= 2 * (shelf(p.x, p.y, 0, 0.42, 0, 0.16) + shelf(p.x, p.y, 0.88, 1, 0.84, 1))
            return v
        }
        // Ridged and high-frequency noise that only matters near sea level: fjords, capes and finger peninsulas.
        let sea0 = quantile(base, 0.5)
        height = (0..<n).map { i in
            let p = Self.unit(i)
            let q = CGPoint(x: p.x + 0.06 * MapLayout.noise(p.x * 9, p.y * 9, seed: seed ^ 0xF13), y: p.y + 0.06 * MapLayout.noise(p.x * 9 + 5, p.y * 9, seed: seed ^ 0xF14))
            let rg = 1 - abs(2 * MapLayout.noise(q.x * 8, q.y * 6, seed: seed ^ 0xF10))
            let rg2 = 1 - abs(2 * MapLayout.noise(q.x * 19, q.y * 14, seed: seed ^ 0xF15))
            let det = 0.9 * (rg - 0.65) + 0.5 * (rg2 - 0.65) + 0.3 * (1 - abs(2 * MapLayout.noise(q.x * 40, q.y * 30, seed: seed ^ 0xF16)) - 0.65) + 0.45 * MapLayout.noise(p.x * 14, p.y * 10.5, seed: seed ^ 0xF11) + 0.3 * MapLayout.noise(p.x * 30, p.y * 22.5, seed: seed ^ 0xF12)
            return base[i] + det * exp(-pow((base[i] - sea0) / 0.5, 2))
        }
        sea = quantile(height, 0.5) // ~50% land: a continent, a second landmass, archipelagos
        land = height.map { $0 >= sea }
        moist = (0..<n).map { Self.moisture(Self.unit($0), seed: seed) }

        // Distance from the coast, and land components (the largest is the main continent).
        edge = [Int](repeating: 0, count: n)
        var queue: [Int] = []
        for i in 0..<n where nb4(i).contains(where: { land[$0] != land[i] }) { edge[i] = 1; queue.append(i) }
        var head = 0
        while head < queue.count {
            let i = queue[head]; head += 1
            for k in nb4(i) where edge[k] == 0 { edge[k] = edge[i] + 1; queue.append(k) }
        }
        component = [Int](repeating: -1, count: n)
        for s in 0..<n where land[s] && component[s] < 0 {
            let id = componentSize.count
            var stack = [s], size = 0
            component[s] = id
            while let i = stack.popLast() {
                size += 1
                for k in nb4(i) where land[k] && component[k] < 0 { component[k] = id; stack.append(k) }
            }
            componentSize.append(size)
        }
        main = componentSize.indices.max { componentSize[$0] < componentSize[$1] } ?? 0
        let mainCells = (0..<n).filter { component[$0] == main && land[$0] }
        if !mainCells.isEmpty {
            let pts = mainCells.map(Self.unit)
            mainCenter = CGPoint(x: pts.map(\.x).reduce(0, +) / Double(pts.count), y: pts.map(\.y).reduce(0, +) / Double(pts.count))
            mainBox = CGRect(x: pts.map(\.x).min()!, y: pts.map(\.y).min()!, width: pts.map(\.x).max()! - pts.map(\.x).min()!, height: pts.map(\.y).max()! - pts.map(\.y).min()!)
        }

        // Mountains: the high land where ridged noise peaks (quantiles, so every seed has some). Forests: moist lowland.
        let landIdx = (0..<n).filter { land[$0] }
        hiCut = quantile(landIdx.map { height[$0] }, 0.7)
        topCut = quantile(landIdx.map { height[$0] }, 0.99)
        func ridge(_ i: Int) -> Double { let p = Self.unit(i); return 1 - abs(2 * MapLayout.noise(p.x * 6, p.y * 4.5, seed: seed ^ 0x77)) }
        let tall = landIdx.filter { height[$0] >= hiCut && edge[$0] >= 3 }
        let ridgeCut = quantile(tall.map(ridge), 0.5)
        mountain = [Bool](repeating: false, count: n)
        for i in tall where ridge(i) >= ridgeCut { mountain[i] = true }
        let green = landIdx.filter { !mountain[$0] && edge[$0] >= 3 }
        moistCut = quantile(green.map { moist[$0] }, 0.72)
        forest = [Bool](repeating: false, count: n)
        for i in green where moist[i] >= moistCut { forest[i] = true }

        // Poisson-ish scatter: shuffled cells, kept when no earlier point is within (sx, sy) (sy in map-width units).
        func scatter(_ cells: [Int], sx: Double, sy: Double, limit: Int = .max) -> [CGPoint] {
            var out: [CGPoint] = [], grid: [Int: [Int]] = [:]
            for i in cells.shuffled(using: &rng) where out.count < limit {
                var p = Self.unit(i)
                p.x += rnd(-0.5, 0.5) / Double(w - 1); p.y += rnd(-0.5, 0.5) / Double(h - 1)
                let bx = Int((p.x / sx).rounded(.down)), by = Int((p.y * 0.75 / sy).rounded(.down))
                var ok = true
                search: for gx in (bx - 1)...(bx + 1) {
                    for gy in (by - 1)...(by + 1) {
                        for k in grid[gx * 10_000 + gy] ?? [] where abs(out[k].x - p.x) < sx && abs(out[k].y - p.y) * 0.75 < sy { ok = false; break search }
                    }
                }
                if ok { grid[bx * 10_000 + by, default: []].append(out.count); out.append(p) }
            }
            return out
        }

        // Massifs: many small overlapping peaks, back to front, with a hatched right flank; foothills beside the ranges.
        let mountainCells = (0..<n).filter { mountain[$0] }
        peakList = scatter(mountainCells, sx: 0.008, sy: 0.009).sorted { $0.y < $1.y }.map { p in
            let s = rnd(0.7, 1.5)
            return Peak(p: p, wd: 0.015 * s, ht: 0.013 * s, jx: rnd(-0.2, 0.2) * 0.015 * s)
        }
        for k in peakList {
            let sh = Self.shapes(k)
            peakBody.addPath(sh.body); peakShade.addPath(sh.shade); peakHatch.addPath(sh.hatch)
        }
        var nearRange = Set<Int>()
        for i in mountainCells {
            for dj in -6...6 { for di in -6...6 {
                let x = i % w + di, y = i / w + dj
                if (0..<w).contains(x), (0..<h).contains(y) { nearRange.insert(y * w + x) }
            } }
        }
        let medianLand = quantile(landIdx.map { height[$0] }, 0.5)
        for p in scatter(landIdx.filter { nearRange.contains($0) && !mountain[$0] && height[$0] >= medianLand && edge[$0] >= 3 }, sx: 0.02, sy: 0.012, limit: 80) {
            hills.move(to: Self.pt(p, -0.007, 0)); hills.addQuadCurve(to: Self.pt(p, 0.007, 0), control: Self.pt(p, 0, -0.012))
        }

        // Trees: the forests are raster masses, so only a sparse fringe of glyphs at their edges.
        func fringe(_ i: Int) -> Bool {
            [(3, 0), (-3, 0), (0, 3), (0, -3), (2, 2), (-2, -2)].contains { d in
                let x = i % w + d.0, y = i / w + d.1
                return (0..<w).contains(x) && (0..<h).contains(y) && !forest[y * w + x]
            }
        }
        trees = scatter((0..<n).filter { forest[$0] && fringe($0) }, sx: 0.016, sy: 0.016).sorted { $0.y < $1.y }
        for p in trees {
            treeInk.move(to: p); treeInk.addLine(to: Self.pt(p, 0, -0.003))
            if rnd(0, 1) < 0.45 {
                var cone = Path()
                cone.addLines([Self.pt(p, -0.0035, -0.002), Self.pt(p, 0, -0.0135), Self.pt(p, 0.0035, -0.002)]); cone.closeSubpath()
                treeFill.addPath(cone); treeInk.addPath(cone)
            } else {
                let c = Self.pt(p, 0, -0.0065), r = 0.0035
                let crown = CGRect(x: c.x - r, y: c.y - r * Self.stretch, width: 2 * r, height: 2 * r * Self.stretch)
                treeFill.addEllipse(in: crown); treeInk.addEllipse(in: crown)
            }
        }

        // Rivers: 8-14 sources in the mountains, steepest descent of a blurred height field with a seeded meander. A
        // river that touches another joins it and stops (a tributary); width grows with the flow gathered upstream;
        // water stuck inland pools in a small lake.
        var flow = height
        for _ in 0..<3 {
            let prev = flow
            for i in 0..<n {
                var sum = 0.0, count = 0.0
                for dj in -1...1 { for di in -1...1 {
                    let x = i % w + di, y = i / w + dj
                    if (0..<w).contains(x), (0..<h).contains(y) { sum += prev[y * w + x]; count += 1 }
                } }
                flow[i] = sum / count
            }
        }
        var owner = [Int](repeating: -1, count: n), starts: [CGPoint] = []
        var cellsOf: [[Int]] = [], rawOf: [[CGPoint]] = [], intoOf: [(Int, Int)?] = []
        let sources = mountainCells.shuffled(using: &rng)
        for (gap, minLen, cap) in [(0.03, 20, 14), (0.02, 10, 10)] {
            for s in sources where cellsOf.count < cap {
                let sp = Self.unit(s)
                if owner[s] >= 0 || starts.contains(where: { MapLayout.dist($0, sp) < gap }) { continue }
                var cur = s, cells = [s], into: (Int, Int)? = nil
                while land[cur], cells.count < 750 {
                    var best = -1, bestV = Double.infinity
                    for dj in -1...1 { for di in -1...1 where di != 0 || dj != 0 {
                        let x = cur % w + di, y = cur / w + dj
                        guard (0..<w).contains(x), (0..<h).contains(y), flow[y * w + x] < flow[cur] else { continue }
                        let v = flow[y * w + x] + rnd(0, 0.0027)
                        if v < bestV { bestV = v; best = y * w + x }
                    } }
                    if best < 0 { break }
                    cur = best; cells.append(cur)
                    var hit = -1 // touching another river (the cell itself or a neighbour) joins it
                    for dj in -2...2 { for di in -2...2 {
                        let x = cur % w + di, y = cur / w + dj
                        if hit < 0, (0..<w).contains(x), (0..<h).contains(y), owner[y * w + x] >= 0 { hit = y * w + x }
                    } }
                    if hit >= 0 { cur = hit; cells.append(cur); into = (owner[cur], cellsOf[owner[cur]].firstIndex(of: cur)!); break }
                }
                guard cells.count >= minLen else { continue }
                starts.append(sp)
                for c in cells where into == nil || c != cur { owner[c] = cellsOf.count }
                if into == nil, land[cur] { lakes.append(Lake(center: Self.unit(cur), rx: 0.009)) }
                var pts = cells.map(Self.unit)
                for k in 1..<(pts.count - 1) { pts[k].x += rnd(-0.3, 0.3) / Double(w - 1); pts[k].y += rnd(-0.3, 0.3) / Double(h - 1) }
                if let (par, pos) = into { pts[pts.count - 1] = rawOf[par][pos] }
                cellsOf.append(cells); rawOf.append(pts); intoOf.append(into)
            }
        }
        var contrib = [[(Int, Double)]](repeating: [], count: cellsOf.count)
        for i in cellsOf.indices.reversed() { // children always come after their parent: flow runs leaf to mouth
            var extra = [Double](repeating: 0, count: cellsOf[i].count), run = 0.0
            for (pos, fl) in contrib[i] { extra[pos] += fl }
            let flows = extra.map { e -> Double in run += e; return 1 + run }
            if let (par, pos) = intoOf[i] { contrib[par].append((pos, flows.last!)) }
            let pts = MapLayout.chaikinOpen(MapLayout.chaikinOpen(rawOf[i]))
            let widths = pts.indices.map { k -> Double in
                let t = Double(k) / Double(max(pts.count - 1, 1)) * Double(flows.count - 1), a = Int(t), b = min(a + 1, flows.count - 1)
                return min(0.0011 + 0.0009 * (flows[a] + (flows[b] - flows[a]) * (t - Double(a))).squareRoot(), 0.006)
            }
            riverFill.addPath(Self.ribbon(pts, widths: widths))
            rivers.insert(pts, at: 0); joined.insert(intoOf[i] != nil, at: 0)
        }
        for p in scatter(landIdx.filter { edge[$0] >= 9 && !mountain[$0] }, sx: 0.2, sy: 0.15, limit: 2) { lakes.append(Lake(center: p, rx: rnd(0.014, 0.022))) }
        for lk in lakes {
            let blob = (0..<9).map { k -> CGPoint in
                let a = Double(k) / 9 * 2 * .pi, r = lk.rx * rnd(0.75, 1.25)
                return Self.pt(lk.center, cos(a) * r, sin(a) * r)
            }
            lakePath.addLines(MapLayout.chaikin(MapLayout.chaikin(blob))); lakePath.closeSubpath()
        }
        wet = (0..<n).map { land[$0] && edge[$0] <= 9 }
        for i in cellsOf.flatMap({ $0 }) {
            for dj in -9...9 { for di in -9...9 {
                let x = i % w + di, y = i / w + dj
                if (0..<w).contains(x), (0..<h).contains(y), land[y * w + x] { wet[y * w + x] = true }
            } }
        }

        // Sea decoration in open water clear of the cartouche and compass: a ship, a serpent, wave marks.
        let open = (0..<n).filter { i in
            let p = Self.unit(i)
            return !land[i] && edge[i] >= 8 && !(p.x < 0.45 && p.y < 0.2) && !(p.x > 0.85 && p.y > 0.8) && (0.07...0.93).contains(p.x)
        }
        let water = scatter(open, sx: 0.11, sy: 0.09, limit: 18)
        for (k, p) in water.enumerated() {
            if k == 0 {
                let z = 0.013
                seaInk.addLines([Self.pt(p, -z, 0), Self.pt(p, z, 0), Self.pt(p, z * 0.65, z * 0.55), Self.pt(p, -z * 0.65, z * 0.55)]); seaInk.closeSubpath()
                seaInk.move(to: p); seaInk.addLine(to: Self.pt(p, 0, -z * 1.9))
                for sail in [[Self.pt(p, z * 0.1, -z * 1.75), Self.pt(p, z * 0.1, -z * 0.2), Self.pt(p, z * 0.95, -z * 0.3)],
                             [Self.pt(p, -z * 0.1, -z * 1.5), Self.pt(p, -z * 0.1, -z * 0.25), Self.pt(p, -z * 0.7, -z * 0.35)]] {
                    var s = Path(); s.addLines(sail); s.closeSubpath()
                    shipFill.addPath(s); seaInk.addPath(s)
                }
            } else if k == 1, edge[Self.cell(p)] >= 10 {
                for j in 0..<3 {
                    let x0 = -0.03 + Double(j) * 0.02
                    seaInk.move(to: Self.pt(p, x0, 0)); seaInk.addQuadCurve(to: Self.pt(p, x0 + 0.014, 0), control: Self.pt(p, x0 + 0.007, -0.014))
                }
                let tip = Self.pt(p, 0.043, -0.012)
                seaInk.move(to: Self.pt(p, 0.03, 0)); seaInk.addQuadCurve(to: tip, control: Self.pt(p, 0.04, -0.002))
                seaInk.addEllipse(in: CGRect(x: tip.x - 0.003, y: tip.y - 0.003 * Self.stretch, width: 0.006, height: 0.006 * Self.stretch))
                seaInk.move(to: Self.pt(p, -0.03, 0)); seaInk.addQuadCurve(to: Self.pt(p, -0.042, -0.006), control: Self.pt(p, -0.038, -0.001))
            } else {
                for dy in [0.0, 0.009] {
                    seaInk.move(to: Self.pt(p, -0.014, dy))
                    seaInk.addQuadCurve(to: Self.pt(p, 0, dy), control: Self.pt(p, -0.007, dy - 0.007))
                    seaInk.addQuadCurve(to: Self.pt(p, 0.014, dy), control: Self.pt(p, 0.007, dy + 0.007))
                }
            }
        }

        // Coast and the ripples around it: real contours at slightly lower thresholds.
        func contours(_ t: Double, passes: Int) -> Path {
            var path = Path()
            for ring in MapLayout.marchingSquares(height, w: w, h: h, threshold: t) {
                var r = ring.map { CGPoint(x: $0.x / Double(w - 1), y: $0.y / Double(h - 1)) }
                for _ in 0..<passes { r = MapLayout.chaikin(r) }
                path.addLines(r); path.closeSubpath()
            }
            return path
        }
        coast = contours(sea, passes: 2)
        ripples = [0.05, 0.1, 0.17].map { contours(sea - $0, passes: 1) }
    }

    /// A river as a filled ribbon with a width per point (map-width units).
    static func ribbon(_ pts: [CGPoint], widths: [Double]) -> Path {
        var left: [CGPoint] = [], right: [CGPoint] = []
        for i in pts.indices {
            let a = pts[max(i - 1, 0)], b = pts[min(i + 1, pts.count - 1)]
            var tx = b.x - a.x, ty = (b.y - a.y) * 0.75
            let len = max(hypot(tx, ty), 1e-9); tx /= len; ty /= len
            let hw = widths[i] / 2
            left.append(CGPoint(x: pts[i].x - ty * hw, y: pts[i].y + tx * hw * stretch))
            right.append(CGPoint(x: pts[i].x + ty * hw, y: pts[i].y - tx * hw * stretch))
        }
        var p = Path(); p.addLines(left + right.reversed()); p.closeSubpath()
        return p
    }
}

/// The coloured shaded relief of a base world: sea and land as two full-map images (so the vector coast can clip the
/// land one exactly), with the mountain massifs inked into the land image. Slow, so build it off the main actor.
struct Relief: @unchecked Sendable { let sea: CGImage; let land: CGImage }

extension BaseWorld {
    func relief(width W: Int = 1200, height H: Int = 900) -> Relief? {
        typealias V = SIMD3<Float>
        let gw = Self.w, gh = Self.h
        func sm(_ t: Float) -> Float { let c = min(max(t, 0), 1); return c * c * (3 - 2 * c) }
        func mix(_ a: V, _ b: V, _ t: Float) -> V { a + (b - a) * min(max(t, 0), 1) }
        func bil(_ g: [Float], _ u: Double, _ v: Double) -> Float {
            let x = min(max(u, 0), 1) * Double(gw - 1), y = min(max(v, 0), 1) * Double(gh - 1)
            let i = min(Int(x), gw - 2), j = min(Int(y), gh - 2), fx = Float(x - Double(i)), fy = Float(y - Double(j))
            let a = g[j * gw + i], b = g[j * gw + i + 1], c = g[(j + 1) * gw + i], d = g[(j + 1) * gw + i + 1]
            return (a * (1 - fx) + b * fx) * (1 - fy) + (c * (1 - fx) + d * fx) * fy
        }
        let hg = height.map(Float.init), mg = moist.map(Float.init)
        let sdg: [Float] = (0..<land.count).map { land[$0] ? Float(edge[$0]) - 0.5 : 0.5 - Float(edge[$0]) }
        let cellUnit = 1 / Float(gw - 1)
        var mtg = (0..<land.count).map { mountain[$0] ? Float(1) : 0 } // rock follows the peaks, softened
        for _ in 0..<3 {
            let prev = mtg
            for i in 0..<mtg.count {
                var sum: Float = 0, count: Float = 0
                for dj in -1...1 { for di in -1...1 {
                    let x = i % gw + di, y = i / gw + dj
                    if (0..<gw).contains(x), (0..<gh).contains(y) { sum += prev[y * gw + x]; count += 1 }
                } }
                mtg[i] = sum / count
            }
        }
        let us = (0..<W).map { ((Double($0) + 0.5) / Double(W) - 0.02) / 0.96 }, vs = (0..<H).map { ((Double($0) + 0.5) / Double(H) - 0.02) / 0.96 }
        var hb = [Float](repeating: 0, count: W * H), hm = hb, tex = hb, sd = hb
        let hi = Float(hiCut), top = Float(topCut), wet = Float(moistCut)
        for y in 0..<H {
            for x in 0..<W {
                let i = y * W + x, b = bil(hg, us[x], vs[y]), t = Float(MapLayout.noise(us[x] * 95, vs[y] * 71.25, seed: seed ^ 0x33))
                let ridged = 1 - abs(2 * Float(MapLayout.noise(us[x] * 40, vs[y] * 30, seed: seed ^ 0x44)))
                hb[i] = b; tex[i] = t; sd[i] = bil(sdg, us[x], vs[y]) * cellUnit
                hm[i] = b + 0.05 * t + sm((b - hi) / 0.25) * 0.1 * ridged + 0.04 * Float(MapLayout.noise(us[x] * 22, vs[y] * 16.5, seed: seed ^ 0x55)) // sculpts the hillshade
            }
        }
        for _ in 0..<2 { // blur, so the gradient doesn't show the height grid's cells
            var tmp = hm
            for y in 0..<H { for x in 0..<W { var sum: Float = 0; for d in -3...3 { sum += hm[y * W + min(max(x + d, 0), W - 1)] }; tmp[y * W + x] = sum / 7 } }
            for y in 0..<H { for x in 0..<W { var sum: Float = 0; for d in -3...3 { sum += tmp[min(max(y + d, 0), H - 1) * W + x] }; hm[y * W + x] = sum / 7 } }
        }
        let deep = V(0.369, 0.549, 0.557), shallow = V(0.50, 0.66, 0.64)
        let meadowA = V(0.663, 0.722, 0.471), meadowB = V(0.561, 0.643, 0.400), ochre = V(0.788, 0.694, 0.478)
        let forestA = V(0.26, 0.42, 0.24), forestB = V(0.33, 0.50, 0.28), tundra = V(0.86, 0.87, 0.83)
        let rock = V(0.627, 0.525, 0.376), snow = V(0.95, 0.95, 0.93)
        var seaBuf = [UInt8](repeating: 255, count: W * H * 4), landBuf = seaBuf
        func put(_ buf: inout [UInt8], _ i: Int, _ c: V) { for k in 0..<3 { buf[i * 4 + k] = UInt8(min(max(c[k] * 255, 0), 255)) } }
        for y in 0..<H {
            for x in 0..<W {
                let i = y * W + x, s = sd[i], t = tex[i]
                if s < 3 * cellUnit { // sea: darker with distance from the coast, a lighter shallow band along it
                    let d = max(0, -s)
                    put(&seaBuf, i, mix(deep * (1 - 0.2 * min(d / 0.25, 1)), shallow, 1 - sm(d / 0.035)) * (1 + 0.06 * t))
                }
                guard s > -3 * cellUnit else { continue }
                let b = hb[i], v = Float(vs[y]), m = bil(mg, us[x], vs[y])
                let dry = sm((v - 0.72) / 0.2), tun = sm((0.17 - v) / 0.1), mt = max(sm(bil(mtg, us[x], vs[y]) * 1.6), 0.25 * sm((b - hi) / 0.25))
                var c = mix(meadowA, meadowB, 0.5 + t * 0.8 + m * 0.3)
                c = mix(c, ochre, dry * 0.9)
                let fm = sm((m - wet) / 0.08 + 0.35) * (1 - mt) * (1 - tun) * (1 - 0.7 * dry)
                c = mix(c, mix(forestA, forestB, 0.5 + t * 1.6), fm * 0.95)
                c = mix(c, tundra, tun)
                c = mix(c, rock, mt)
                c = mix(c, snow, sm((b - top) / 0.12) * mt)
                // Hillshade, light from the north-west, slopes exaggerated.
                let gx = hm[y * W + min(x + 1, W - 1)] - hm[y * W + max(x - 1, 0)], gy = hm[min(y + 1, H - 1) * W + x] - hm[max(y - 1, 0) * W + x]
                let nx = -gx * 60, ny = -gy * 60, lit = (-0.55 * nx - 0.55 * ny + 0.63) / (nx * nx + ny * ny + 1).squareRoot()
                c *= min(max(1 + (0.5 + 1.3 * mt) * (lit - 0.63), 0.62), 1.25) * (1 + 0.08 * t) // gentle on plains, sculpted in ranges
                c *= 1 - 0.22 * (1 - sm(max(0, s) / 0.012)) // land darkens right at the coast
                put(&landBuf, i, c)
            }
        }
        let space = CGColorSpaceCreateDeviceRGB(), info = CGImageAlphaInfo.noneSkipLast.rawValue
        let seaImage = seaBuf.withUnsafeMutableBytes {
            CGContext(data: $0.baseAddress, width: W, height: H, bitsPerComponent: 8, bytesPerRow: W * 4, space: space, bitmapInfo: info)?.makeImage()
        }
        let landImage = landBuf.withUnsafeMutableBytes { raw -> CGImage? in
            guard let ctx = CGContext(data: raw.baseAddress, width: W, height: H, bitsPerComponent: 8, bytesPerRow: W * 4, space: space, bitmapInfo: info) else { return nil }
            ctx.translateBy(x: 0, y: CGFloat(H)); ctx.scaleBy(x: 1, y: -1)
            ctx.setLineJoin(.round)
            let t = CGAffineTransform(a: Double(W) * 0.96, b: 0, c: 0, d: Double(H) * 0.96, tx: Double(W) * 0.02, ty: Double(H) * 0.02)
            let inkC = CGColor(red: 0.16, green: 0.1, blue: 0.06, alpha: 0.95)
            for k in peakList { // back to front, so nearer peaks cover the ones behind
                let sh = Self.shapes(k)
                let body = sh.body.applying(t).cgPath
                ctx.addPath(body); ctx.setFillColor(CGColor(red: 0.72, green: 0.62, blue: 0.45, alpha: 1)); ctx.fillPath()
                ctx.addPath(sh.shade.applying(t).cgPath); ctx.setFillColor(CGColor(red: 0.28, green: 0.19, blue: 0.10, alpha: 0.6)); ctx.fillPath()
                if k.ht > 0.0155 { ctx.addPath(sh.cap.applying(t).cgPath); ctx.setFillColor(CGColor(red: 0.95, green: 0.94, blue: 0.9, alpha: 0.85)); ctx.fillPath() }
                ctx.addPath(sh.hatch.applying(t).cgPath); ctx.setStrokeColor(inkC); ctx.setLineWidth(0.5); ctx.strokePath()
                ctx.addPath(body); ctx.setLineWidth(1.0); ctx.strokePath()
            }
            return ctx.makeImage()
        }
        guard let seaImage, let landImage else { return nil }
        return Relief(sea: seaImage, land: landImage)
    }
}

// MARK: - Drawing

private enum Ink {
    static let ink = Color(red: 0.20, green: 0.13, blue: 0.08)
    static let paper = Color(red: 0.91, green: 0.83, blue: 0.65)
    static let paperLight = Color(red: 0.96, green: 0.91, blue: 0.76)
    static let paperDark = Color(red: 0.78, green: 0.66, blue: 0.45)
    static let land = Color(red: 0.91, green: 0.90, blue: 0.70)
    static let water = Color(red: 0.25, green: 0.33, blue: 0.40)
    static let table = Color(red: 0.16, green: 0.11, blue: 0.08)
    static let leaf = Color(red: 0.42, green: 0.50, blue: 0.28)
    static let lake = Color(red: 0.55, green: 0.71, blue: 0.68)
    static let rock = Color(red: 0.8, green: 0.71, blue: 0.54)
}

/// Everything the map paints, as a pure function of places, geometry and the zoom/pan.
struct MapScene {
    let places: [MapPlace]
    let geometry: MapGeometry
    let base: BaseWorld
    let relief: Relief?
    let seed: UInt64
    let title: String
    let typeface: ReaderSettings.Typeface
    let selected: String?

    static func mapRect(_ size: CGSize) -> CGRect {
        let w = min(max(size.width - 40, 100), max(size.height - 40, 100) * 4 / 3), h = w * 3 / 4
        return CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h)
    }

    /// Unit square → points: the whole map rect minus a 2% margin (the base world keeps water under the cartouche and compass).
    static func transform(_ r: CGRect) -> CGAffineTransform {
        CGAffineTransform(a: r.width * 0.96, b: 0, c: 0, d: r.height * 0.96, tx: r.minX + r.width * 0.02, ty: r.minY + r.height * 0.02)
    }
    static func point(_ u: CGPoint, in r: CGRect) -> CGPoint { u.applying(transform(r)) }
    static func compassCentre(_ r: CGRect) -> CGPoint { CGPoint(x: r.maxX - 74, y: r.maxY - 74) }

    /// The place nearest `p` (map space) within reach, if any.
    func hit(_ p: CGPoint, size: CGSize, zoom: Double) -> String? {
        let r = Self.mapRect(size)
        return places.compactMap { pl -> (String, Double)? in
            guard let u = geometry.positions[pl.name] else { return nil }
            let q = Self.point(u, in: r)
            let d = hypot(q.x - p.x, q.y - p.y)
            return d < 26 / zoom ? (pl.name, d) : nil
        }.min { $0.1 < $1.1 }?.0
    }

    func draw(_ c: inout GraphicsContext, size: CGSize, zoom: Double, pan: CGSize) {
        c.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Ink.table))
        c.translateBy(x: size.width / 2 + pan.width, y: size.height / 2 + pan.height)
        c.scaleBy(x: zoom, y: zoom)
        c.translateBy(x: -size.width / 2, y: -size.height / 2)
        let r = Self.mapRect(size)
        var rng = SeededRNG(state: seed)
        parchment(&c, r, &rng)
        c.drawLayer { l in
            l.clip(to: Path(r))
            terrain(&l, r)
            if relief != nil { // the paper's stains and vignette over the colour, so it still reads as an old print
                var again = SeededRNG(state: seed)
                l.drawLayer { o in o.opacity = 0.28; parchment(&o, r, &again) }
            }
            roads(&l, r)
            symbols(&l, r)
        }
        border(&c, r)
        cartouche(&c, r)
        compass(&c, Self.compassCentre(r), radius: 44)
    }

    private func path(_ pts: [CGPoint], in r: CGRect, closed: Bool) -> Path {
        var p = Path()
        p.addLines(pts.map { Self.point($0, in: r) })
        if closed { p.closeSubpath() }
        return p
    }

    // MARK: Parchment

    private func parchment(_ c: inout GraphicsContext, _ r: CGRect, _ rng: inout SeededRNG) {
        c.drawLayer { l in
            l.clip(to: Path(r))
            l.fill(Path(r), with: .linearGradient(Gradient(colors: [Ink.paperLight, Ink.paper, Ink.paperDark.opacity(0.8)]),
                                                  startPoint: r.origin, endPoint: CGPoint(x: r.maxX, y: r.maxY)))
            for _ in 0..<26 { // stains
                let p = CGPoint(x: .random(in: r.minX...r.maxX, using: &rng), y: .random(in: r.minY...r.maxY, using: &rng))
                let rad = Double.random(in: 40...130, using: &rng)
                let tint = Bool.random(using: &rng) ? Ink.paperDark : Color(red: 0.62, green: 0.45, blue: 0.25)
                l.fill(Path(ellipseIn: CGRect(x: p.x - rad, y: p.y - rad, width: rad * 2, height: rad * 2)),
                       with: .radialGradient(Gradient(colors: [tint.opacity(0.16), tint.opacity(0)]), center: p, startRadius: 0, endRadius: rad))
            }
            for _ in 0..<700 { // speckle
                let p = CGPoint(x: .random(in: r.minX...r.maxX, using: &rng), y: .random(in: r.minY...r.maxY, using: &rng))
                let s = Double.random(in: 0.6...1.8, using: &rng)
                l.fill(Path(ellipseIn: CGRect(x: p.x, y: p.y, width: s, height: s)), with: .color(Ink.ink.opacity(.random(in: 0.05...0.25, using: &rng))))
            }
            l.fill(Path(r), with: .radialGradient(Gradient(stops: [.init(color: .clear, location: 0.55), .init(color: Color(red: 0.35, green: 0.2, blue: 0.08).opacity(0.5), location: 1)]),
                                                  center: CGPoint(x: r.midX, y: r.midY), startRadius: 0, endRadius: hypot(r.width, r.height) / 2))
        }
    }

    // MARK: Land and water

    /// The base world: sea wash, rhumb lines, ripples, sea decoration, then land with its terrain. Every path is
    /// precomputed in unit space; a frame only maps them to the rect and paints a few dozen shapes.
    private func terrain(_ c: inout GraphicsContext, _ r: CGRect) {
        let t = Self.transform(r), b = base, rl = relief
        let soft = Ink.ink.opacity(0.55), foam = rl == nil ? Ink.water : Ink.paperLight
        if let rl { c.draw(Image(decorative: rl.sea, scale: 1).interpolation(.high), in: r) } else { c.fill(Path(r), with: .color(Ink.water.opacity(0.12))) }
        var rhumb = Path()
        let o = Self.compassCentre(r)
        for k in 0..<16 {
            let a = Double(k) * .pi / 8
            rhumb.move(to: o); rhumb.addLine(to: CGPoint(x: o.x + cos(a) * r.width * 1.5, y: o.y + sin(a) * r.width * 1.5))
        }
        c.stroke(rhumb, with: .color(rl == nil ? Ink.ink.opacity(0.1) : Ink.paperLight.opacity(0.14)), lineWidth: 0.6)
        for (k, ring) in b.ripples.enumerated() { c.stroke(ring.applying(t), with: .color(foam.opacity((rl == nil ? 0.4 : 0.3) - 0.1 * Double(k))), lineWidth: 0.8) }
        c.fill(b.shipFill.applying(t), with: .color(Ink.paperLight))
        c.stroke(b.seaInk.applying(t), with: .color(foam.opacity(rl == nil ? 0.65 : 0.75)), style: StrokeStyle(lineWidth: 0.9, lineCap: .round, lineJoin: .round))
        let land = b.coast.applying(t), eo = FillStyle(eoFill: true)
        if rl == nil { c.fill(land, with: .color(Ink.land), style: eo) }
        c.drawLayer { l in
            l.clip(to: land, style: eo)
            if let rl { l.draw(Image(decorative: rl.land, scale: 1).interpolation(.high), in: r) } else { l.stroke(land, with: .color(Ink.paperDark.opacity(0.35)), lineWidth: 12) }
            l.stroke(b.hills.applying(t), with: .color(soft), style: StrokeStyle(lineWidth: 0.9, lineCap: .round))
            l.fill(b.treeFill.applying(t), with: .color(Ink.leaf.opacity(0.8)))
            l.stroke(b.treeInk.applying(t), with: .color(soft), lineWidth: 0.6)
            l.fill(b.riverFill.applying(t), with: .color(Ink.water))
            let lakes = b.lakePath.applying(t)
            l.fill(lakes, with: .color(Ink.lake)); l.stroke(lakes, with: .color(Ink.ink.opacity(0.7)), lineWidth: 1)
            if rl == nil { // the relief image already carries the massifs
                let body = b.peakBody.applying(t)
                l.fill(body, with: .color(Ink.rock)); l.fill(b.peakShade.applying(t), with: .color(Ink.ink.opacity(0.3)))
                l.stroke(b.peakHatch.applying(t), with: .color(soft), lineWidth: 0.5)
                l.stroke(body, with: .color(soft), style: StrokeStyle(lineWidth: 0.9, lineJoin: .round))
            }
        }
        c.stroke(land, with: .color(Ink.ink), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
    }

    private func roads(_ c: inout GraphicsContext, _ r: CGRect) {
        for road in geometry.roads {
            c.stroke(path(road, in: r, closed: false), with: .color(Ink.ink.opacity(0.7)), style: StrokeStyle(lineWidth: 1, lineCap: .round, dash: [4, 3]))
        }
    }

    // MARK: Symbols and labels

    private func symbols(_ c: inout GraphicsContext, _ r: CGRect) {
        let ordered = places.filter { geometry.positions[$0.name] != nil }
            .sorted { (MapLayout.settlements.contains($0.kind) ? 0 : 1, $0.name) < (MapLayout.settlements.contains($1.kind) ? 0 : 1, $1.name) }
        var taken: [CGRect] = []
        for p in ordered {
            let at = Self.point(geometry.positions[p.name]!, in: r)
            var rng = SeededRNG(state: MapLayout.seed(p.name))
            let box = glyph(&c, p.kind, at, &rng)
            if p.name == selected {
                c.stroke(Path(ellipseIn: CGRect(x: at.x - 17, y: at.y - 21, width: 34, height: 34)), with: .color(.accentColor), style: StrokeStyle(lineWidth: 2, dash: [5, 3]))
            }
            taken.append(box)
        }
        for p in ordered { // labels after every glyph so none hides under a symbol
            let at = Self.point(geometry.positions[p.name]!, in: r)
            let broad = ["sea", "region", "river", "lake", "plains", "desert", "swamp", "island"].contains(p.kind)
            let text = Text(p.kind == "sea" || p.kind == "region" ? p.name.uppercased() : p.name)
                .font(typeface.font(size: broad ? 12 : 13)).foregroundStyle(broad ? Ink.water : Ink.ink)
            let styled = broad ? text.italic().tracking(p.kind == "sea" || p.kind == "region" ? 3 : 1) : text
            let resolved = c.resolve(styled)
            let s = resolved.measure(in: CGSize(width: 400, height: 60))
            let candidates: [CGPoint] = broad
                ? [at, CGPoint(x: at.x, y: at.y + 16), CGPoint(x: at.x, y: at.y - 16), CGPoint(x: at.x, y: at.y + 32), CGPoint(x: at.x, y: at.y - 32)]
                : [CGPoint(x: at.x, y: at.y + 8 + s.height / 2), CGPoint(x: at.x, y: at.y - 26 - s.height / 2),
                   CGPoint(x: at.x + 12 + s.width / 2, y: at.y - 3), CGPoint(x: at.x - 12 - s.width / 2, y: at.y - 3),
                   CGPoint(x: at.x, y: at.y + 8 + s.height * 1.5)]
            func rect(_ m: CGPoint) -> CGRect { CGRect(x: m.x - s.width / 2, y: m.y - s.height / 2, width: s.width, height: s.height).insetBy(dx: -2, dy: -1) }
            var pick = candidates[0], fewest = Int.max
            for m in candidates {
                let n = taken.filter { $0.intersects(rect(m)) }.count
                if n < fewest { fewest = n; pick = m }
                if n == 0 { break }
            }
            taken.append(rect(pick))
            for (dx, dy) in [(-1.0, 0.0), (1, 0), (0, -1), (0, 1)] { // paper halo keeps ink legible over the coast
                let halo = c.resolve(styled.foregroundStyle(Ink.paperLight.opacity(0.8)))
                c.draw(halo, at: CGPoint(x: pick.x + dx, y: pick.y + dy), anchor: .center)
            }
            c.draw(resolved, at: pick, anchor: .center)
        }
    }

    /// Draws the inked symbol for `kind` standing on `p`; returns the box it covers (for label avoidance).
    private func glyph(_ c: inout GraphicsContext, _ kind: String, _ p: CGPoint, _ rng: inout SeededRNG) -> CGRect {
        let lw = 1.1
        func tower(_ c: inout GraphicsContext, _ x: Double, _ w: Double, _ h: Double) {
            let body = CGRect(x: x - w / 2, y: p.y - h, width: w, height: h)
            c.fill(Path(body), with: .color(Ink.paperLight)); c.stroke(Path(body), with: .color(Ink.ink), lineWidth: lw)
            let step = w / 5
            for i in [0, 2, 4] {
                let m = CGRect(x: body.minX + step * Double(i), y: body.minY - 3, width: step, height: 3)
                c.fill(Path(m), with: .color(Ink.paperLight)); c.stroke(Path(m), with: .color(Ink.ink), lineWidth: 0.8)
            }
            c.fill(Path(CGRect(x: x - 1, y: p.y - 4, width: 2, height: 4)), with: .color(Ink.ink))
        }
        func peak(_ c: inout GraphicsContext, _ x: Double, _ y: Double, _ w: Double, _ h: Double) {
            var tri = Path(); tri.addLines([CGPoint(x: x - w / 2, y: y), CGPoint(x: x, y: y - h), CGPoint(x: x + w / 2, y: y)]); tri.closeSubpath()
            var shade = Path(); shade.addLines([CGPoint(x: x, y: y - h), CGPoint(x: x + w * 0.08, y: y), CGPoint(x: x + w / 2, y: y)]); shade.closeSubpath()
            c.fill(tri, with: .color(Ink.paperLight)); c.fill(shade, with: .color(Ink.ink.opacity(0.45)))
            c.stroke(tri, with: .color(Ink.ink), style: StrokeStyle(lineWidth: lw, lineJoin: .round))
        }
        func column(_ c: inout GraphicsContext, _ x: Double, _ h: Double, broken: Bool) {
            var col = Path()
            col.addRect(CGRect(x: x - 1.5, y: p.y - h, width: 3, height: h))
            c.fill(col, with: .color(Ink.paperLight)); c.stroke(col, with: .color(Ink.ink), lineWidth: 0.9)
            if !broken { c.stroke(Path { $0.move(to: CGPoint(x: x - 3, y: p.y - h)); $0.addLine(to: CGPoint(x: x + 3, y: p.y - h)) }, with: .color(Ink.ink), lineWidth: 1.2) }
        }
        switch kind {
        case "mountain", "mountains":
            let spots: [(Double, Double, Double, Double)] = kind == "mountain" ? [(0, 0, 22, 18)] : [(-11, 3, 18, 14), (9, 4, 20, 16), (0, -2, 26, 22)]
            for s in spots { peak(&c, p.x + s.0, p.y + s.1, s.2, s.3) }
            return CGRect(x: p.x - 18, y: p.y - 24, width: 36, height: 28)
        case "forest":
            for _ in 0..<9 {
                let t = CGPoint(x: p.x + .random(in: -16...16, using: &rng), y: p.y + .random(in: -10...8, using: &rng))
                c.stroke(Path { $0.move(to: t); $0.addLine(to: CGPoint(x: t.x, y: t.y + 5)) }, with: .color(Ink.ink), lineWidth: 0.9)
                let crown = Path(ellipseIn: CGRect(x: t.x - 3.5, y: t.y - 4, width: 7, height: 7))
                c.fill(crown, with: .color(Ink.leaf.opacity(0.7))); c.stroke(crown, with: .color(Ink.ink), lineWidth: 0.8)
            }
            return CGRect(x: p.x - 20, y: p.y - 14, width: 40, height: 28)
        case "city":
            tower(&c, p.x - 7, 6, 10); tower(&c, p.x + 7, 6, 9); tower(&c, p.x, 8, 15)
            return CGRect(x: p.x - 12, y: p.y - 21, width: 24, height: 24)
        case "castle", "fortress":
            let wall = CGRect(x: p.x - 9, y: p.y - 7, width: 18, height: 7)
            c.fill(Path(wall), with: .color(Ink.paperLight)); c.stroke(Path(wall), with: .color(Ink.ink), lineWidth: lw)
            tower(&c, p.x - 9, 7, 14); tower(&c, p.x + 9, 7, 14)
            if kind == "fortress" { tower(&c, p.x, 8, 17) }
            return CGRect(x: p.x - 14, y: p.y - 22, width: 28, height: 25)
        case "town", "village":
            let r = kind == "town" ? 3.2 : 2.4, ring = r + 3
            c.stroke(Path(ellipseIn: CGRect(x: p.x - ring, y: p.y - ring - 3, width: ring * 2, height: ring * 2)), with: .color(Ink.ink), lineWidth: 1)
            c.fill(Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r - 3, width: r * 2, height: r * 2)), with: .color(Ink.ink))
            return CGRect(x: p.x - ring, y: p.y - ring * 2 - 3, width: ring * 2, height: ring * 2 + 6)
        case "temple", "ruins":
            let ruin = kind == "ruins"
            for (i, dx) in [-6.0, 0, 6].enumerated() { column(&c, p.x + dx, ruin ? [9, 5, 7][i] : 10, broken: ruin) }
            if !ruin {
                var roof = Path(); roof.addLines([CGPoint(x: p.x - 9, y: p.y - 10), CGPoint(x: p.x, y: p.y - 16), CGPoint(x: p.x + 9, y: p.y - 10)]); roof.closeSubpath()
                c.fill(roof, with: .color(Ink.paperLight)); c.stroke(roof, with: .color(Ink.ink), lineWidth: lw)
            }
            return CGRect(x: p.x - 11, y: p.y - 18, width: 22, height: 21)
        case "desert":
            for _ in 0..<28 {
                let t = CGPoint(x: p.x + .random(in: -18...18, using: &rng), y: p.y + .random(in: -10...10, using: &rng))
                c.fill(Path(ellipseIn: CGRect(x: t.x, y: t.y, width: 1.5, height: 1.5)), with: .color(Ink.ink.opacity(0.75)))
            }
            return CGRect(x: p.x - 20, y: p.y - 12, width: 40, height: 24)
        case "swamp":
            for dx in [-12.0, -4, 5, 13] {
                let b = CGPoint(x: p.x + dx, y: p.y + .random(in: -4...4, using: &rng))
                for k in [-2.0, 0, 2] { c.stroke(Path { $0.move(to: b); $0.addLine(to: CGPoint(x: b.x + k, y: b.y - 6)) }, with: .color(Ink.leaf), lineWidth: 0.9) }
                c.stroke(Path { $0.move(to: CGPoint(x: b.x - 4, y: b.y + 1)); $0.addLine(to: CGPoint(x: b.x + 4, y: b.y + 1)) }, with: .color(Ink.water.opacity(0.7)), lineWidth: 0.8)
            }
            return CGRect(x: p.x - 18, y: p.y - 12, width: 36, height: 18)
        case "sea", "region", "river", "lake", "plains", "island":
            return CGRect(x: p.x, y: p.y, width: 0, height: 0)
        default:
            var d = Path(); d.addLines([CGPoint(x: p.x, y: p.y - 7), CGPoint(x: p.x + 4, y: p.y - 3), CGPoint(x: p.x, y: p.y + 1), CGPoint(x: p.x - 4, y: p.y - 3)]); d.closeSubpath()
            c.fill(d, with: .color(Ink.ink))
            return CGRect(x: p.x - 5, y: p.y - 8, width: 10, height: 10)
        }
    }

    // MARK: Ornaments

    private func border(_ c: inout GraphicsContext, _ r: CGRect) {
        c.stroke(Path(r.insetBy(dx: 6, dy: 6)), with: .color(Ink.ink), lineWidth: 3)
        c.stroke(Path(r.insetBy(dx: 14, dy: 14)), with: .color(Ink.ink), lineWidth: 0.9)
        let inner = r.insetBy(dx: 14, dy: 14)
        for (x, y) in [(inner.minX, inner.minY), (inner.maxX, inner.minY), (inner.minX, inner.maxY), (inner.maxX, inner.maxY)] {
            var d = Path(); d.addLines([CGPoint(x: x, y: y - 7), CGPoint(x: x + 7, y: y), CGPoint(x: x, y: y + 7), CGPoint(x: x - 7, y: y)]); d.closeSubpath()
            c.fill(d, with: .color(Ink.paper)); c.stroke(d, with: .color(Ink.ink), lineWidth: 1.3)
            c.fill(Path(ellipseIn: CGRect(x: x - 1.5, y: y - 1.5, width: 3, height: 3)), with: .color(Ink.ink))
        }
    }

    private func cartouche(_ c: inout GraphicsContext, _ r: CGRect) {
        let name = title.count > 36 ? String(title.prefix(35)) + "…" : title
        let head = c.resolve(Text(name.isEmpty ? "The World" : "The World of \(name)").font(typeface.font(size: 21).weight(.semibold)).foregroundStyle(Ink.ink))
        let sub = c.resolve(Text("Places you've read about · drawn on this device").font(typeface.font(size: 11)).italic().foregroundStyle(Ink.ink.opacity(0.75)))
        let hs = head.measure(in: CGSize(width: 600, height: 60)), ss = sub.measure(in: CGSize(width: 600, height: 40))
        let box = CGRect(x: r.minX + 26, y: r.minY + 26, width: max(hs.width, ss.width) + 44, height: 66)
        let frame = Path(roundedRect: box, cornerRadius: 10)
        c.fill(frame, with: .color(Ink.paperLight.opacity(0.9)))
        c.stroke(frame, with: .color(Ink.ink), lineWidth: 1.8)
        c.stroke(Path(roundedRect: box.insetBy(dx: 4, dy: 4), cornerRadius: 7), with: .color(Ink.ink), lineWidth: 0.7)
        c.draw(head, at: CGPoint(x: box.midX, y: box.minY + 26), anchor: .center)
        c.draw(sub, at: CGPoint(x: box.midX, y: box.minY + 49), anchor: .center)
    }

    private func compass(_ c: inout GraphicsContext, _ o: CGPoint, radius R: Double) {
        c.stroke(Path(ellipseIn: CGRect(x: o.x - R * 0.7, y: o.y - R * 0.7, width: R * 1.4, height: R * 1.4)), with: .color(Ink.ink), lineWidth: 1)
        c.stroke(Path(ellipseIn: CGRect(x: o.x - R * 0.76, y: o.y - R * 0.76, width: R * 1.52, height: R * 1.52)), with: .color(Ink.ink.opacity(0.5)), lineWidth: 0.6)
        func point(_ i: Int, _ len: Double, _ width: Double) {
            let a = (Double(i) * 45 - 90) * .pi / 180
            let tip = CGPoint(x: o.x + cos(a) * len, y: o.y + sin(a) * len)
            let l = CGPoint(x: o.x + cos(a - .pi / 2) * width, y: o.y + sin(a - .pi / 2) * width)
            let rr = CGPoint(x: o.x + cos(a + .pi / 2) * width, y: o.y + sin(a + .pi / 2) * width)
            var dark = Path(); dark.addLines([tip, o, l]); dark.closeSubpath()
            var light = Path(); light.addLines([tip, o, rr]); light.closeSubpath()
            c.fill(dark, with: .color(Ink.ink)); c.fill(light, with: .color(Ink.paperLight))
            var whole = Path(); whole.addLines([tip, l, rr]); whole.closeSubpath()
            c.stroke(whole, with: .color(Ink.ink), style: StrokeStyle(lineWidth: 0.9, lineJoin: .round))
        }
        for i in [1, 3, 5, 7] { point(i, R * 0.62, R * 0.1) }
        for i in [0, 2, 4, 6] { point(i, R, R * 0.14) }
        c.fill(Path(ellipseIn: CGRect(x: o.x - 2.5, y: o.y - 2.5, width: 5, height: 5)), with: .color(Ink.ink))
        c.draw(c.resolve(Text("N").font(typeface.font(size: 14).weight(.bold)).foregroundStyle(Ink.ink)), at: CGPoint(x: o.x, y: o.y - R - 10), anchor: .center)
    }
}

// MARK: - View

/// The map of the world as the reader has seen it: drawn like an antique chart, pinch to zoom, tap a place for its card.
struct WorldMapView: View {
    let companion: CompanionModel
    let typeface: ReaderSettings.Typeface

    @State private var geometry = MapGeometry()
    @State private var world: BaseWorld?
    @State private var relief: Relief?
    @State private var worldSeed: UInt64 = 0
    @State private var selected: String?
    @State private var zoom = 1.0
    @State private var baseZoom = 1.0
    @State private var pan = CGSize.zero
    @State private var basePan = CGSize.zero
    // Gemini's own painting of the world. Builds with a key show a generating screen until it is ready; only builds
    // without one draw the procedural map.
    @State private var art: CGImage?
    @State private var paintError: String?
    @State private var shareCardPNG: Data?

    private func makeScene(selected: String?) -> MapScene? {
        world.map { MapScene(places: companion.places, geometry: geometry, base: $0, relief: relief, seed: MapLayout.seed(companion.bookId),
                             title: companion.bookTitle, typeface: typeface, selected: selected) }
    }

    /// Names the art for this place set; empty while there is nothing to paint (no key, or places still coming).
    private var artName: String {
        guard Gemini.key != nil, !companion.findingPlaces, !companion.places.isEmpty else { return "" }
        return Companion.mapArtName(title: companion.bookTitle, places: companion.places)
    }

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let scene = makeScene(selected: selected)
            ZStack {
                Canvas { c, s in
                    c.fill(Path(CGRect(origin: .zero, size: s)), with: .color(Ink.table))
                    guard let art else { if Gemini.key == nil { scene?.draw(&c, size: s, zoom: zoom, pan: pan) }; return }
                    c.translateBy(x: s.width / 2 + pan.width, y: s.height / 2 + pan.height) // same zoom and pan as MapScene.draw
                    c.scaleBy(x: zoom, y: zoom)
                    c.translateBy(x: -s.width / 2, y: -s.height / 2)
                    let r = MapScene.mapRect(s)
                    c.draw(c.resolve(Image(decorative: art, scale: 1)), in: r)
                }
                    .gesture(DragGesture(minimumDistance: 6)
                        .onChanged { pan = clamp(CGSize(width: basePan.width + $0.translation.width, height: basePan.height + $0.translation.height), size) }
                        .onEnded { _ in basePan = pan })
                    .simultaneousGesture(MagnifyGesture()
                        .onChanged { zoom = min(max(baseZoom * $0.magnification, 1), 4); pan = clamp(pan, size) }
                        .onEnded { _ in baseZoom = zoom; basePan = pan })
                    .onTapGesture(count: 2) { withAnimation(.snappy) { zoom = 1; baseZoom = 1; pan = .zero; basePan = .zero } }
                    .onTapGesture { l in
                        let at = CGPoint(x: size.width / 2 + (l.x - size.width / 2 - pan.width) / zoom,
                                            y: size.height / 2 + (l.y - size.height / 2 - pan.height) / zoom)
                        withAnimation(.snappy) { selected = art == nil ? scene?.hit(at, size: size, zoom: zoom) : nil } // the painting has its own layout: places are picked below
                    }
                    .accessibilityLabel("Map of the world")
                    .accessibilityHint("Pinch to zoom, tap a place for details")
                if !companion.findingPlaces && companion.places.isEmpty {
                    Text(Companion.unavailableReason ?? "No places stand out yet in what you've read.")
                        .font(typeface.companionFont).multilineTextAlignment(.center)
                        .padding(20).frame(maxWidth: 420)
                        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22))
                } else if Gemini.key != nil, art == nil {
                    generating
                }
                VStack {
                    HStack(spacing: 8) {
                        Button { companion.showingMap = false } label: { Image(systemName: "xmark").frame(width: 32, height: 32) }
                            .buttonStyle(.glass).buttonBorderShape(.circle)
                            .accessibilityLabel("Close map")
                        Text(companion.boundaryLabel)
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .glassEffect(.regular, in: .capsule)
                        Spacer()
                        if companion.library != nil {
                            Button {
                                companion.openSceneComposer(kind: .place, title: "\(companion.bookTitle) Scene")
                            } label: {
                                Label("Create Scene", systemImage: "wand.and.stars")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.glass).buttonBorderShape(.capsule)

                            Button {
                                companion.showingWorldGallery = true
                            } label: {
                                Label("World Gallery", systemImage: "photo.on.rectangle.angled")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.glass).buttonBorderShape(.capsule)
                        }
                    }
                    Spacer()
                    bottom
                }
                .padding(16)
            }
            .ignoresSafeArea()
        }
        .onAppear { rebuild() }
        .onChange(of: companion.places) { rebuild() }
        .onChange(of: companion.bookId) { rebuild() }
        .task(id: artName) { await paint() }
        .sheet(isPresented: Bindable(companion).showingWorldGallery) {
            if let library = companion.library {
                BookWorldGalleryView(library: library, bookId: companion.bookId, title: companion.bookTitle)
            }
        }
        .sheet(item: Bindable(companion).sceneComposerTarget) { target in
            if let library = companion.library {
                SceneComposerSheet(
                    library: library,
                    target: target,
                    clearedAssets: companion.clearedWorldAssets
                ) { _ in
                    Task { await companion.refreshClearedWorldAssets() }
                }
            }
        }
    }

    /// Cached art is shown as is; otherwise one Gemini call paints the world from the places' description.
    private func paint() async {
        art = nil; paintError = nil
        let name = artName
        guard let key = Gemini.key, !name.isEmpty else { return }
        let companionCache = Companion(bookId: companion.bookId)
        if let data = companionCache.cachedMapArt(name) { art = Companion.image(data); return }
        do {
            let out = try await Gemini.image(Companion.mapPrompt(title: companion.bookTitle, places: companion.places), aspect: "4:3", key: key)
            try Task.checkCancellation()
            guard let image = Companion.image(out.data) else { throw Gemini.Failure(message: "The painted map could not be read.") }
            companionCache.saveMapArt(out.data, name: name, ext: out.ext)
            await companion.recordMapInWorldArchive(title: "World of \(companion.bookTitle)", data: out.data, ext: out.ext)
            art = image
        } catch is CancellationError {
        } catch { if !Task.isCancelled { paintError = error.localizedDescription } }
    }

    /// Shown while the places are found and Gemini paints, or when the painting failed.
    private var generating: some View {
        VStack(spacing: 14) {
            Image(systemName: paintError == nil ? "map" : "exclamationmark.triangle")
                .font(.system(size: 44, weight: .light))
                .symbolEffect(.pulse, isActive: paintError == nil)
            Text(paintError == nil ? "Painting your map" : "Couldn't paint the map").font(typeface.font(size: 22).weight(.semibold))
            Text(paintError ?? (companion.findingPlaces ? companion.status ?? "Finding the places you've read about…"
                                                        : "Drawing the world from the pages you've read…"))
                .font(typeface.companionFont).foregroundStyle(.secondary).multilineTextAlignment(.center)
            if paintError == nil { ProgressView().tint(Color(red: 0.96, green: 0.92, blue: 0.84)).padding(.top, 4) }
        }
        .foregroundStyle(Color(red: 0.96, green: 0.92, blue: 0.84))
        .padding(28).frame(maxWidth: 420)
        .accessibilityElement(children: .combine)
    }

    /// The base world is built once per book; only the places are snapped again when they change.
    private func rebuild() {
        guard Gemini.key == nil else { return } // the procedural map is only drawn without Gemini
        let seed = MapLayout.seed(companion.bookId)
        let base = world != nil && worldSeed == seed ? world! : MapLayout.world(seed: seed)
        if world == nil || worldSeed != seed { // the relief takes a moment: draw the vector map until it is ready
            relief = nil
            let job = Task.detached(priority: .utility) { base.relief() }
            Task { let r = await job.value; if worldSeed == seed { relief = r } }
        }
        world = base; worldSeed = seed
        geometry = MapLayout.build(companion.places, seed: seed, world: base)
    }

    private func clamp(_ p: CGSize, _ size: CGSize) -> CGSize {
        let x = size.width * (zoom - 1) / 2 + 40, y = size.height * (zoom - 1) / 2 + 40
        return CGSize(width: min(max(p.width, -x), x), height: min(max(p.height, -y), y))
    }

    // Controls sit at the bottom (thumb reach): the tapped place's card, then status and Redraw.
    private var bottom: some View {
        VStack(spacing: 10) {
            if let place = companion.places.first(where: { $0.name == selected }) { card(place).transition(.move(edge: .bottom).combined(with: .opacity)) }
            if art != nil {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(companion.places) { p in
                            Button(p.name) { withAnimation(.snappy) { selected = selected == p.name ? nil : p.name } }
                                .buttonStyle(.glass).buttonBorderShape(.capsule)
                                .tint(selected == p.name ? .accentColor : nil)
                        }
                    }
                    .padding(.horizontal, 4)
                }
                .scrollClipDisabled()
            }
            HStack(spacing: 12) {
                if Gemini.key == nil, companion.findingPlaces, let status = companion.status {
                    Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        .padding(.horizontal, 12).padding(.vertical, 8).glassEffect(.regular, in: .capsule)
                }
                Button("Redraw", systemImage: "arrow.clockwise") {
                    selected = nil
                    Companion(bookId: companion.bookId).removeMapArt(artName); art = nil // repaint once the places are back
                    companion.drawMap(refresh: true)
                }
                    .buttonStyle(.glass).buttonBorderShape(.capsule)
                    .disabled(companion.isWorking)
                if let art {
                    Button("Share Card", systemImage: "square.and.arrow.up") {
                        shareCardPNG = ShareCardRenderer.renderPNG(
                            WorldMapShareCard(bookTitle: companion.bookTitle, mapImage: art),
                            proposedSize: CGSize(width: 675, height: 540)
                        )
                    }
                    .buttonStyle(.glass).buttonBorderShape(.capsule)
                }
            }
        }
        .frame(maxWidth: 520)
        .sheet(isPresented: Binding(get: { shareCardPNG != nil }, set: { if !$0 { shareCardPNG = nil } })) {
            if let shareCardPNG { ShareCardPreviewSheet(title: "World Map Card", pngData: shareCardPNG) }
        }
    }

    private func card(_ p: MapPlace) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(p.name).font(typeface.font(size: 20).weight(.semibold))
                Text(p.kind.capitalized).font(.caption2).foregroundStyle(.secondary)
                    .padding(.horizontal, 8).padding(.vertical, 2).background(.fill.secondary, in: .capsule)
            }
            Text(p.summary).font(typeface.companionFont).lineSpacing(3).frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 8) {
                Button("Tell Me More", systemImage: "sparkles") { companion.showingMap = false; companion.whoIs(p.name, title: "About this place") }
                    .buttonStyle(.glassProminent).buttonBorderShape(.capsule)
                Button("Preview Passage", systemImage: "book.pages") {
                    Task { await companion.previewPassage(matching: p.name, label: p.name) }
                }
                .buttonStyle(.glass).buttonBorderShape(.capsule)
                if companion.library != nil {
                    Button("Create Scene", systemImage: "wand.and.stars") {
                        companion.openSceneComposer(
                            entryKey: SceneComposerService.entryKey(for: p.name),
                            kind: .place,
                            title: p.name,
                            summary: "\(p.kind.capitalized). \(p.summary)"
                        )
                    }
                    .buttonStyle(.glass).buttonBorderShape(.capsule)
                }
            }
            Text("Save Passage / Return — previewing holds your reading place.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22))
    }
}

// MARK: - Gemini map art

extension Companion {
    /// One painting per place set: `map-world-<hash>` (the extension is whatever Gemini returned).
    static func mapArtName(title: String, places: [MapPlace]) -> String {
        let lines = places.map { "\($0.name)|\($0.kind)" }.sorted().joined(separator: "\n") + title
        return "map-world-" + String(MapLayout.seed(lines), radix: 16)
    }

    func cachedMapArt(_ name: String) -> Data? {
        ["png", "jpg"].lazy.compactMap { try? Data(contentsOf: cacheDir.appending(path: "\(name).\($0)")) }.first
    }

    func saveMapArt(_ data: Data, name: String, ext: String) {
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        try? data.write(to: cacheDir.appending(path: "\(name).\(ext)"), options: .atomic)
    }

    func removeMapArt(_ name: String) {
        guard !name.isEmpty else { return }
        for ext in ["png", "jpg"] { try? FileManager.default.removeItem(at: cacheDir.appending(path: "\(name).\(ext)")) }
    }

    static func image(_ data: Data) -> CGImage? {
        CGImageSourceCreateWithData(data as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
    }

    /// Everything Gemini needs to paint the world from scratch: each place, what it is, and where it lies.
    static func mapPrompt(title: String, places: [MapPlace]) -> String {
        let list = places.map { p in
            let at = p.near.isEmpty ? "" : p.direction.isEmpty ? " Near \(p.near)." : " Lies \(p.direction) of \(p.near)."
            return "- \(p.name) (\(p.kind)): \(p.summary)\(at)"
        }.joined(separator: "\n")
        return """
        An original, richly detailed, hand-painted atlas map of the world of the novel \u{201C}\(title)\u{201D}, painted from scratch as one finished illustration, seen from directly above with north at the top.

        Every place below must appear, labelled with its exact name, and placed so the directions given are true:
        \(list)

        Geography: invent believable terrain that fits these places: coastlines with bays, headlands and small islands; rivers that run from the mountains to the sea and taper toward their source; mountain ranges, hills, forests, plains, marshes where they make sense; roads linking the settlements. Draw each place to match its kind and description: cities and towns as small clusters of illustrated buildings, ports with harbours and boats, castles and fortresses with walls and towers, ruins broken and overgrown, islands ringed by sea, mountains as shaded peaks.

        Art direction: aged cream parchment with subtle stains and visible fibres; fine sepia ink linework; translucent watercolour washes in natural terrain colours: deep greens for forests, ochres and tans for plains and deserts, grey-violet shaded mountains with snow-capped peaks drawn in relief with hachures; blue-green shallows grading to deep blue sea with fine ripple lines; tiny individually drawn trees; a decorative compass rose; an ornate title cartouche reading \u{201C}\(title)\u{201D}; elegant hand-lettered serif labels that stay crisp and readable.

        Composition: the whole world fits inside the frame with a margin around it; the listed places spread across the map rather than crowded together; nothing cut off at the edges.

        No modern elements, no grid, no legend, and no text beyond the listed labels and the title. Spell every label exactly as given.
        """
    }
}
