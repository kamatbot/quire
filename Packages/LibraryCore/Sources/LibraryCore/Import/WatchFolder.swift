// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Darwin
import Foundation
import Observation

/// Watches a user-chosen folder on macOS and automatically imports newly added books.
@MainActor @Observable public final class WatchFolderMonitor {
    public static let supportedExtensions: Set<String> = ["epub", "pdf", "mobi", "azw3", "cbz"]
    public static let bookmarkKey = "watchFolder.bookmark"

    public private(set) var folderURL: URL?
    public private(set) var isActive = false
    public private(set) var isScanning = false
    public private(set) var lastImportedCount = 0
    public private(set) var lastScanDate: Date?
    public private(set) var lastError: String?

    private struct FileFingerprint: Equatable {
        var size: Int64
        var modifiedAt: Date?
    }

    private let library: Library
    private let userDefaults: UserDefaults
    private let debounceInterval: Duration
    private let stabilityInterval: Duration
    private let watcher = DirectoryWatcher()
    @ObservationIgnored private var debounceTask: Task<Void, Never>?
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    // ponytail: in memory only, so each launch's first scan re-hashes every file in the folder (import skips them as
    // duplicates); persist fingerprints next to the bookmark if people keep large folders here.
    @ObservationIgnored private var processedFiles: [URL: FileFingerprint] = [:]

    public init(
        library: Library,
        userDefaults: UserDefaults = .standard,
        debounceInterval: Duration = .milliseconds(1500),
        stabilityInterval: Duration = .milliseconds(350)
    ) {
        self.library = library
        self.userDefaults = userDefaults
        self.debounceInterval = debounceInterval
        self.stabilityInterval = stabilityInterval
    }

    /// Restores and starts watching the previously bookmarked drop folder, if any.
    public func restoreSavedFolder() {
        guard let data = userDefaults.data(forKey: Self.bookmarkKey) else { return }
        var scoped: URL?
        do {
            var isStale = false
            let url = try URL(
                resolvingBookmarkData: data,
                options: .withSecurityScope,
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
            let accessed = url.startAccessingSecurityScopedResource()
            if accessed { scoped = url }
            if isStale, let refreshed = try? url.bookmarkData(
                options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            ) {
                userDefaults.set(refreshed, forKey: Self.bookmarkKey)
            }
            try startWatching(url: url, isSecurityScoped: accessed)
        } catch {
            scoped?.stopAccessingSecurityScopedResource()
            lastError = error.localizedDescription
            isActive = false
        }
    }

    /// Selects a folder, persists a security-scoped bookmark, and begins watching it.
    public func setFolder(_ url: URL) throws {
        let accessed = url.startAccessingSecurityScopedResource()
        do {
            let bookmark = try url.bookmarkData(
                options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            userDefaults.set(bookmark, forKey: Self.bookmarkKey)
            try startWatching(url: url, isSecurityScoped: accessed)
        } catch {
            if accessed { url.stopAccessingSecurityScopedResource() }
            lastError = error.localizedDescription
            throw error
        }
    }

    /// Stops watching the folder and optionally clears the persisted bookmark.
    public func stop(clearBookmark: Bool = true) {
        debounceTask?.cancel()
        debounceTask = nil
        scanTask?.cancel()
        scanTask = nil
        watcher.stop()
        isActive = false
        isScanning = false
        if clearBookmark {
            userDefaults.removeObject(forKey: Self.bookmarkKey)
            folderURL = nil
            processedFiles.removeAll()
            lastError = nil
        }
    }

    /// Triggers an immediate scan of the watched folder.
    public func scanNow() async {
        guard isActive else { return }
        debounceTask?.cancel()
        debounceTask = nil
        await performScan(force: true)
    }

    private func startWatching(url: URL, isSecurityScoped: Bool) throws {
        debounceTask?.cancel()
        debounceTask = nil
        scanTask?.cancel()
        scanTask = nil
        if folderURL != url { processedFiles.removeAll() }

        try watcher.start(url: url, isSecurityScoped: isSecurityScoped) { [weak self] in
            Task { @MainActor [weak self] in
                self?.scheduleDebouncedScan()
            }
        }
        folderURL = url
        isActive = true
        lastError = nil
        scanTask = Task { [weak self] in
            await self?.performScan(force: false)
        }
    }

    private func scheduleDebouncedScan() {
        guard isActive else { return }
        debounceTask?.cancel()
        debounceTask = Task { [weak self, debounceInterval] in
            try? await Task.sleep(for: debounceInterval)
            guard !Task.isCancelled else { return }
            await self?.performScan(force: false)
        }
    }

    private func performScan(force: Bool) async {
        guard isActive, let folderURL else { return }
        guard !isScanning else {
            scheduleDebouncedScan()
            return
        }
        isScanning = true
        defer { isScanning = false }

        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        let items: [URL]
        do {
            items = try FileManager.default.contentsOfDirectory(
                at: folderURL,
                includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles]
            )
        } catch {
            lastError = error.localizedDescription
            return
        }

        var candidates: [(url: URL, size: Int64)] = []
        for url in items {
            let ext = url.pathExtension.lowercased()
            guard Self.supportedExtensions.contains(ext) else { continue }
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true else { continue }
            let size = Int64(values.fileSize ?? 0)
            let fp = FileFingerprint(size: size, modifiedAt: values.contentModificationDate)
            if !force, processedFiles[url] == fp { continue }
            candidates.append((url, size))
        }

        guard !candidates.isEmpty else {
            lastScanDate = Date()
            return
        }

        // Wait briefly and re-check sizes so files still being copied finish writing before hashing/importing.
        try? await Task.sleep(for: stabilityInterval)
        guard !Task.isCancelled, isActive else { return }

        var stable: [(url: URL, fingerprint: FileFingerprint)] = []
        var needsRetry = false
        for candidate in candidates {
            guard let values = try? candidate.url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else {
                continue
            }
            let currentSize = Int64(values.fileSize ?? 0)
            if currentSize > 0, currentSize == candidate.size {
                stable.append((candidate.url, FileFingerprint(size: currentSize, modifiedAt: values.contentModificationDate)))
            } else {
                needsRetry = true
            }
        }

        if !stable.isEmpty {
            let results = await library.importFiles(stable.map(\.url))
            var importedCount = 0
            var failures: [String] = []
            for (entry, result) in zip(stable, results) {
                processedFiles[entry.url] = entry.fingerprint
                switch result {
                case .imported:
                    importedCount += 1
                case .duplicate:
                    break
                case .failed(let reason):
                    failures.append("\(entry.url.lastPathComponent): \(reason)")
                }
            }
            lastImportedCount = importedCount
            lastError = failures.first
        }
        lastScanDate = Date()

        if needsRetry {
            scheduleDebouncedScan()
        }
    }
}

private final class DirectoryWatcher: @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.quire.watchFolder", qos: .utility)
    private let lock = NSLock()
    private var source: (any DispatchSourceFileSystemObject)?
    private var securityScopedURL: URL?

    func start(url: URL, isSecurityScoped: Bool, onWrite: @escaping @Sendable () -> Void) throws {
        stop()
        let fd = Darwin.open(url.path, O_EVTONLY)
        guard fd >= 0 else { // the caller still owns the security scope here and ends it
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: queue)
        src.setEventHandler(handler: onWrite)
        src.setCancelHandler {
            Darwin.close(fd)
        }
        lock.withLock {
            source = src
            securityScopedURL = isSecurityScoped ? url : nil
        }
        src.resume()
    }

    func stop() {
        let (oldSource, oldURL) = lock.withLock { () -> ((any DispatchSourceFileSystemObject)?, URL?) in
            let s = source
            let u = securityScopedURL
            source = nil
            securityScopedURL = nil
            return (s, u)
        }
        oldSource?.cancel()
        oldURL?.stopAccessingSecurityScopedResource()
    }

    deinit {
        stop()
    }
}
