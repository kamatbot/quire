// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import SwiftUI
import AppKit
typealias PlatformImage = NSImage

/// Covers the web view while a page turns: the old page at once, then the curl once `curl.new` arrives.
/// It takes every touch, so nothing reaches the page mid-turn.
struct PageCurlOverlay: View {
    let curl: EPUBReaderModel.PageCurl
    let color: Color
    let done: () -> Void

    var body: some View {
        CurlFlip(curl: curl, color: color, done: done)
            .contentShape(Rectangle())
            .onTapGesture {}
    }
}

/// Mac: the turning page swings around the spine edge with perspective, shaded as it goes, with a shadow on the page below.
private struct CurlFlip: View {
    let curl: EPUBReaderModel.PageCurl
    let color: Color
    let done: () -> Void
    @State private var t = 0.0

    var body: some View {
        CurlFrame(old: curl.old, new: curl.new ?? curl.old, forward: curl.dir > 0, color: color, t: t)
            .onChange(of: curl.new != nil) { _, ready in
                guard ready else { return }
                withAnimation(.easeInOut(duration: 0.45)) { t = 1 } completion: { done() }
            }
    }
}

/// One frame of the flip; `t` (0…1) is animatable so the shading follows the easing too.
private struct CurlFrame: View, @preconcurrency Animatable {
    let old: NSImage, new: NSImage
    let forward: Bool
    let color: Color
    var t: Double
    var animatableData: Double {
        get { t }
        set { t = newValue }
    }

    var body: some View {
        // f: 0 = page flat, 1 = edge-on. Forward turns the old page away, backward brings the new one down.
        let f = forward ? t : 1 - t
        GeometryReader { g in
            ZStack {
                color
                Image(nsImage: forward ? new : old).resizable()
                LinearGradient(colors: [.black.opacity(0.35), .clear], startPoint: .leading, endPoint: .trailing)
                    .frame(width: 90)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .offset(x: g.size.width * cos(f * .pi / 2))
                    .opacity(sin(f * .pi))
                Image(nsImage: forward ? old : new).resizable()
                    .overlay(Color.black.opacity(0.35 * f))
                    .rotation3DEffect(.degrees(-90 * f), axis: (0, 1, 0), anchor: .leading, perspective: 0.5)
            }
            .clipped()
        }
    }
}
