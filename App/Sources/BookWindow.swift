// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import CoreGraphics
import Foundation
import ImageIO
import LibraryCore
import Observation
import os
import Synchronization

/// One page of rows with its own observation, so loading or evicting page N only invalidates the cells reading page N.
@MainActor @Observable final class PageSlot {
    var rows: [BookSummary]?
}

/// Windowed view of one `BookQuery` for the grid and list: a live total plus pages of `BookSummary`
/// fetched on demand. Cells call `prefetch(_:)` when they appear and read `self[i]` in their body.
@MainActor @Observable final class BookWindow {
    static let pageSize = 120
    /// Pages kept in memory (LRU). A screenful of covers is well under one page, so this covers fast scrolling both ways.
    static let maxPages = 8

    let library: Library
    var query: BookQuery
    /// "Recently Added": cap the total at the number of books added within `Library.recentlyAddedWindow`
    /// (the query sorts by date added, so the first n rows are exactly those books).
    /// Set together with `query` (the sidebar reuses one window for every list); `run` reads it.
    var recentOnly: Bool

    private(set) var count = 0
    private(set) var hasLoaded = false
    /// Bumped when a new query drops every page: cells on screen ask for their page again.
    private(set) var epoch = 0
    /// The query `count` belongs to; differs from `query` while a new one is loading.
    private(set) var shownQuery: BookQuery?
    // ponytail: one slot per page ever touched (≤ count/120 tiny objects), never freed; evicting only clears `rows`.
    @ObservationIgnored private var slots: [Int: PageSlot] = [:]
    @ObservationIgnored private var lru: [Int] = []
    @ObservationIgnored private var inFlight: Set<Int> = []
    @ObservationIgnored private var generation = 0
    /// A new query is waiting for its page 0: the previous rows stay on screen until it lands, then everything swaps.
    @ObservationIgnored private var resetting = false
    /// The new query's total, shown when its page 0 lands so the count and the rows change together.
    @ObservationIgnored private var pendingCount = 0
    @ObservationIgnored private var queryStart: ContinuousClock.Instant?

    init(library: Library, query: BookQuery, recentOnly: Bool = false) {
        self.library = library
        self.query = query
        self.recentOnly = recentOnly
    }

    /// Reading creates the page's slot if needed, so the reader is notified when that page lands.
    private func slot(_ p: Int) -> PageSlot {
        if let s = slots[p] { return s }
        let s = PageSlot()
        slots[p] = s
        return s
    }

    subscript(index: Int) -> BookSummary? {
        guard let page = slot(index / Self.pageSize).rows else { return nil }
        let i = index % Self.pageSize
        return i < page.count ? page[i] : nil
    }

    var loadedPageCount: Int { slots.values.count { $0.rows != nil } }

    /// Ensures the page holding `index` (and the next one when close to its end) is loaded.
    func prefetch(_ index: Int) {
        for p in Set([index / Self.pageSize, (index + Self.pageSize / 2) / Self.pageSize]) where p * Self.pageSize < count && (!resetting || p == 0) {
            lru.removeAll { $0 == p }
            lru.append(p)
            if slots[p]?.rows == nil { load(p) }
        }
    }

    /// Observes the query's total until cancelled. Run it from `.task(id: window.query)` so a new query restarts it.
    func run() async {
        let query = query
        // ponytail: searching inside Recently Added searches every book (sorted by date added), because BookQuery has
        // no date filter and LibraryCore's Queries.swift is not ours to edit; add `.addedSince(Date)` to BookQuery.Filter.
        let cap = recentOnly && query.search.isEmpty
        queryStart = .now
        do {
            var last: WindowSnapshot?
            var newQuery = true
            for try await snap in library.observe({ db in try Library.windowSnapshot(db, query, recentCap: cap) }) {
                // A commit that changed nothing shown (a sync clearing `dirty`) refreshes nothing.
                if snap != last { last = snap; refresh(count: snap.count, newQuery: newQuery); newQuery = false }
            }
        } catch is CancellationError {
        } catch {
            Perf.log.error("book window observation failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// Something shown changed: keep showing the current rows and re-fetch only the pages nearest the scroll position;
    /// the rest are dropped and reload through `prefetch` when scrolled to. A new query (sort, search, scope) fetches only
    /// page 0, keeps showing the old rows until it lands, then drops every other page at once (cells on screen ask again
    /// through `epoch`) instead of re-sorting the whole library once per cached page.
    private func refresh(count n: Int, newQuery: Bool) {
        generation += 1
        inFlight.removeAll()
        if newQuery || resetting {
            resetting = n > 0
            if n > 0 { pendingCount = n; load(0) } else { count = 0; shownQuery = query; hasLoaded = true; dropPages(except: nil); epoch += 1 }
            return
        }
        count = n
        shownQuery = query
        hasLoaded = true
        let keep = Set(lru.suffix(3))
        for (p, s) in slots where s.rows != nil && (p * Self.pageSize >= n || !keep.contains(p)) { s.rows = nil }
        lru.removeAll { slots[$0]?.rows == nil }
        if lru.isEmpty, n > 0 { load(0) }
        for p in lru { load(p) }
    }

    private func dropPages(except keep: Int?) {
        for (p, s) in slots where p != keep { s.rows = nil }
        lru.removeAll { $0 != keep }
    }

    private func load(_ p: Int) {
        guard inFlight.insert(p).inserted else { return }
        let gen = generation, query = query
        Task {
            let rows = try? await library.books(query, offset: p * Self.pageSize, limit: Self.pageSize)
            guard gen == generation else { return }
            inFlight.remove(p)
            guard let rows else { return }
            if resetting {
                guard p == 0 else { return }
                resetting = false
                count = pendingCount
                shownQuery = query
                hasLoaded = true
                dropPages(except: 0)
                epoch += 1
            }
            slot(p).rows = rows
            if !lru.contains(p) { lru.append(p) }
            while lru.count > Self.maxPages { slots[lru.removeFirst()]?.rows = nil }
            #if DEBUG
            if let start = queryStart {
                queryStart = nil
                Perf.queryAnswered(query, count: count, ms: Perf.ms(.now - start))
            }
            #endif
        }
    }
}

/// Decoded thumbnails, bounded by bytes. Cells cancel by leaving the screen.
final class CoverCache: Sendable {
    static let shared = CoverCache(costLimit: 96 << 20) // ≈ 230 grid covers at 267×400

    private nonisolated(unsafe) let cache = NSCache<NSString, CGImage>() // NSCache is thread-safe
    /// Decoding blocks, so it gets its own threads: a screenful of simultaneous decodes on Swift's cooperative pool
    /// parks every pool thread behind ImageIO and nothing async in the app completes again. Four at a time: a screenful
    /// of HEICs decodes 1.3–3× faster than serially.
    private let queue: OperationQueue = {
        let q = OperationQueue()
        q.name = "cover-decode"
        q.qualityOfService = .userInitiated
        q.maxConcurrentOperationCount = 4
        return q
    }()

    /// One decode per cover however many cells ask; `waiters` lets the last cell leaving cancel it.
    private final class Cancel: Sendable { let flag = Mutex(false) }
    private struct Job { let task: Task<CGImage?, Never>; let cancel: Cancel; var waiters: Int }
    private struct State { var jobs: [String: Job] = [:]; var missing: [String: ContinuousClock.Instant] = [:] }
    private let state = Mutex(State())
    // ponytail: a missing file is not retried for 30 s (covers arrive later through sync); retry on a sync-finished signal.
    private static let missingFor = Duration.seconds(30)

    init(costLimit: Int) { cache.totalCostLimit = costLimit }

    private static func key(_ url: URL, _ maxPixel: Int?) -> String { maxPixel.map { "\(url.path)@\($0)" } ?? url.path }

    func cached(_ url: URL, maxPixel: Int? = nil) -> CGImage? { cache.object(forKey: Self.key(url, maxPixel) as NSString) }

    /// Returns nil if the file is missing/unreadable, or if the calling task was cancelled before its turn to decode.
    /// `maxPixel` decodes straight to a thumbnail with that longest side instead of the full file.
    func image(for url: URL, maxPixel: Int? = nil) async -> CGImage? {
        let key = Self.key(url, maxPixel)
        if let hit = cache.object(forKey: key as NSString) { return hit }
        let joined: (task: Task<CGImage?, Never>, cancel: Cancel)? = state.withLock { st in
            if let at = st.missing[key] {
                if .now - at < Self.missingFor { return nil }
                st.missing[key] = nil
            }
            if var job = st.jobs[key] {
                job.waiters += 1
                st.jobs[key] = job
                return (job.task, job.cancel)
            }
            let cancel = Cancel()
            let task = Task<CGImage?, Never> {
                let image: CGImage? = await withCheckedContinuation { done in
                    queue.addOperation { done.resume(returning: cancel.flag.withLock { $0 } ? nil : self.decode(url, key, maxPixel)) }
                }
                state.withLock { st in
                    if st.jobs[key]?.cancel === cancel { st.jobs[key] = nil }
                    if image == nil, !cancel.flag.withLock({ $0 }) { st.missing[key] = .now }
                }
                return image
            }
            st.jobs[key] = Job(task: task, cancel: cancel, waiters: 1)
            return (task, cancel)
        }
        guard let joined else { return nil }
        return await withTaskCancellationHandler {
            await joined.task.value
        } onCancel: {
            state.withLock { st in
                guard var job = st.jobs[key], job.cancel === joined.cancel else { return }
                job.waiters -= 1
                if job.waiters == 0 { job.cancel.flag.withLock { $0 = true }; st.jobs[key] = nil } else { st.jobs[key] = job }
            }
        }
    }

    private func decode(_ url: URL, _ key: String, _ maxPixel: Int?) -> CGImage? {
        if let hit = cache.object(forKey: key as NSString) { return hit }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let image: CGImage?
        if let maxPixel {
            image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                kCGImageSourceShouldCacheImmediately: true,
            ] as CFDictionary)
        } else {
            image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        }
        guard let image else { return nil }
        cache.setObject(image, forKey: key as NSString, cost: image.bytesPerRow * image.height)
        return image
    }
}

/// DEBUG-only timing log: `log stream --predicate 'subsystem == "app.quire.reader"'`.
enum Perf {
    static let log = Logger(subsystem: "app.quire.reader", category: "perf")

    static func ms(_ d: Duration) -> Double {
        Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
    }

    #if DEBUG
    @MainActor static var firstFrameLogged = false
    @MainActor static var searchTypedAt: ContinuousClock.Instant?

    /// Kernel start time of this process, so launch timing includes dyld and framework loading.
    static let processStart: Date = {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return Date() }
        let tv = info.kp_proc.p_starttime
        return Date(timeIntervalSince1970: Double(tv.tv_sec) + Double(tv.tv_usec) / 1e6)
    }()

    @MainActor static func firstGridFrame() {
        guard !firstFrameLogged else { return }
        firstFrameLogged = true
        let ms = Date().timeIntervalSince(processStart) * 1000
        log.notice("⏱ launch → first grid frame: \(ms, format: .fixed(precision: 0), privacy: .public) ms")
    }

    @MainActor static func queryAnswered(_ q: BookQuery, count: Int, ms: Double) {
        guard !q.search.isEmpty else { return }
        let typed = searchTypedAt.map { Perf.ms(.now - $0) } ?? -1
        searchTypedAt = nil
        log.notice("⏱ search '\(q.search, privacy: .public)': \(count) hits, query → first page \(ms, format: .fixed(precision: 1), privacy: .public) ms, keystroke → first page \(typed, format: .fixed(precision: 1), privacy: .public) ms (incl. 150 ms debounce)")
    }
    #endif
}
