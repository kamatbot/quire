// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import LibraryCore
import SwiftUI

/// Series page footer: gaps in the numbering and a button that opens the volume to read next.
struct SeriesBar: View {
    let library: Library
    let series: String
    let open: (String) -> Void
    @State private var status = SeriesStatus()

    var body: some View {
        HStack(spacing: 12) {
            if !status.missing.isEmpty {
                Text("Missing: " + status.missing.prefix(12).map(String.init).joined(separator: ", ")
                     + (status.missing.count > 12 ? ", …" : ""))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if let next = status.next {
                Button { open(next.id) } label: { Text("Continue: \(next.title)").lineLimit(1) }
                    .buttonStyle(.borderedProminent)
            }
        }
        .font(.callout)
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(.bar, in: .capsule)
        .padding()
        .opacity(status.next == nil && status.missing.isEmpty ? 0 : 1) // nothing to show until the first read lands
        .task(id: series) {
            let series = series
            do { for try await s in library.observe({ try Library.seriesStatus($0, series: series) }) where s != status { status = s } } catch {}
        }
    }
}
