// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import LibraryCore
import Observation

struct ImportSummary: Identifiable {
    let id = UUID()
    var added: [String] = []
    var existing: [String] = []
    var skipped: [CalibreImportReport.Skipped] = []
    var firstID: String? { added.first ?? existing.first }

    mutating func append(_ results: [ImportResult], from urls: [URL]) {
        for (url, result) in zip(urls, results) {
            switch result {
            case .imported(let id): added.append(id)
            case .duplicate(let id): existing.append(id)
            case .failed(let reason): skipped.append(.init(title: url.lastPathComponent, reason: reason))
            }
        }
    }
}

/// Window-scoped so a folder can finish after switching to a different shelf.
@MainActor @Observable final class Importer {
    private(set) var total = 0
    private(set) var done = 0
    private(set) var running = false
    var report: ImportSummary?
    var openID: String?
    @ObservationIgnored private var result = ImportSummary()
    @ObservationIgnored private var batches = 0
    @ObservationIgnored private var folderImport = false

    private func begin(count: Int) {
        if batches == 0 {
            result = ImportSummary()
            done = 0
            total = 0
            folderImport = false
            running = true
        }
        batches += 1
        total += count
    }

    private func finish() {
        batches -= 1
        guard batches == 0 else { return }
        running = false
        if !folderImport, total == 1, result.skipped.isEmpty, let id = result.firstID {
            openID = id
        } else {
            report = result
        }
    }

    func failed(_ error: Error) {
        guard (error as? CocoaError)?.code != .userCancelled else { return }
        report = ImportSummary(skipped: [.init(title: "Couldn’t open selection", reason: error.localizedDescription)])
    }

    func run(_ urls: [URL], into library: Library, removeAfter: Bool = false) {
        guard !urls.isEmpty else { return }
        begin(count: urls.count)
        Task(priority: .utility) {
            let results = await library.importFiles(urls) { @MainActor i in
                self.done += 1
                if removeAfter { try? FileManager.default.removeItem(at: urls[i].deletingLastPathComponent()) }
            }
            result.append(results, from: urls)
            finish()
        }
    }

    func runCalibre(_ folder: URL, into library: Library) {
        guard !running else { return }
        begin(count: 0)
        folderImport = true
        Task(priority: .utility) {
            let scoped = folder.startAccessingSecurityScopedResource()
            defer {
                if scoped { folder.stopAccessingSecurityScopedResource() }
                finish()
            }
            do {
                let report = try await library.importCalibreLibrary(at: folder) {
                    @MainActor [self] done, total in
                    self.done = done
                    self.total = total
                }
                result.added += report.importedIDs
                result.existing += report.duplicateIDs
                result.skipped += report.skipped
            } catch {
                result.skipped.append(.init(title: folder.lastPathComponent, reason: error.localizedDescription))
            }
        }
    }
}
