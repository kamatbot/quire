// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import SwiftUI

/// The app's own light/dark choice (library, Book Clubs, sheets). The reader keeps its own paper themes.
/// Dark is the default: the Nocturne look the app shipped with.
enum AppAppearance: String {
    case dark, light
    static let key = "appAppearance"
    var scheme: ColorScheme { self == .dark ? .dark : .light }
    var toggled: AppAppearance { self == .dark ? .light : .dark }
}

extension Color {
    /// A color that follows the SwiftUI color scheme it is drawn in.
    init(light: Color, dark: Color) {
        self.init(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(dark) : NSColor(light) })
    }
}
