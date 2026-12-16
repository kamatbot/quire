// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import AVFoundation
import CryptoKit
import Foundation
import PhononTTS
import ZIPFoundation

/// Phonon's on-device English voices for Read Aloud. The model is downloaded on first use rather than shipped,
/// since most readers never use audio.
@MainActor @Observable
public final class NaturalVoice {
    public static let shared = NaturalVoice()

    public enum State: Equatable, Sendable {
        case notInstalled
        case downloading(Double)
        /// Verifying, unzipping and compiling for this device (about 10 s the first time).
        case preparing
        case ready
        case failed(String)
    }

    /// Read Aloud voice identifiers. Apple voice identifiers never start with `quire.`.
    public static let maleVoiceID = "quire.phonon.default"
    public static let femaleVoiceID = "quire.phonon.Everly"
    public static let downloadSizeText = "94 MB"
    /// Set once the first-tap offer was answered either way, so it is shown only once.
    static let offeredKey = "ReaderKit.naturalVoiceOffered"

    // ponytail: pinned to the Phonon v0.8.5 GitHub release asset; host a copy if GitHub ever moves or throttles it.
    nonisolated static let modelURL = URL(string: "https://github.com/gradium-ai/xn-ptts/releases/download/v0.8.5/phonon-31m-en-coreml.zip")!
    nonisolated static let modelSHA256 = "f62ac0ff6835f2523cdab2ce22d4d956e046e55364194467a342c42e48524718"

    public private(set) var state: State
    @ObservationIgnored private var downloadGeneration = 0
    @ObservationIgnored private var job: Task<Void, Never>?
    @ObservationIgnored private var loading: Task<Phonon, Error>?
    @ObservationIgnored private let downloadOverride: (@Sendable (@escaping @Sendable (Double) -> Void) async throws -> Void)?
    @ObservationIgnored private let removeOverride: (@Sendable () -> Void)?

    convenience init() {
        self.init(isInstalledCheck: { PhononModels.isInstalled() }, downloadHandler: nil, removeHandler: nil)
    }

    init(
        isInstalledCheck: @escaping @Sendable () -> Bool,
        downloadHandler: (@Sendable (@escaping @Sendable (Double) -> Void) async throws -> Void)? = nil,
        removeHandler: (@Sendable () -> Void)? = nil
    ) {
        self.state = isInstalledCheck() ? .ready : .notInstalled
        self.downloadOverride = downloadHandler
        self.removeOverride = removeHandler
    }

    public var isInstalled: Bool { state == .ready }
    public var isDownloadingOrPreparing: Bool {
        switch state {
        case .downloading, .preparing: true
        default: false
        }
    }

    public static func isNatural(_ voiceID: String?) -> Bool { voiceID?.hasPrefix("quire.phonon.") == true }

    /// Phonon voice name for a Read Aloud voice identifier.
    static func phononVoice(_ voiceID: String) -> String { String(voiceID.dropFirst("quire.phonon.".count)) }

    /// Phonon speaks English only; a chapter with no language tag is assumed English.
    static func speaks(_ language: String?) -> Bool {
        guard let language, !language.isEmpty else { return true }
        return language.lowercased().hasPrefix("en")
    }

    /// Whether the first tap on Read Aloud should offer the download.
    public static func shouldOffer(defaults: UserDefaults?) -> Bool {
        guard let defaults, !shared.isInstalled, !defaults.bool(forKey: offeredKey) else { return false }
        if case .notInstalled = shared.state { return true }
        return false
    }

    public static func markOffered(defaults: UserDefaults?) {
        defaults?.set(true, forKey: offeredKey)
    }

    /// Downloads, verifies and installs the model, then loads it. Safe to call again after a failure.
    public func download() {
        switch state {
        case .downloading, .preparing, .ready: return
        case .notInstalled, .failed: break
        }
        downloadGeneration &+= 1
        let generation = downloadGeneration
        state = .downloading(0)
        let overrideHandler = downloadOverride
        let progressUpdate: @Sendable (Double) -> Void = { [weak self] fraction in
            let target = self
            Task { @MainActor in
                guard let target, target.downloadGeneration == generation, case .downloading = target.state else { return }
                target.state = .downloading(fraction)
            }
        }
        job = Task { [weak self] in
            do {
                if let overrideHandler {
                    try await overrideHandler(progressUpdate)
                    try Task.checkCancellation()
                    self?.state = .ready
                    return
                }
                let zip = try await Self.fetch(progress: progressUpdate)
                defer { try? FileManager.default.removeItem(at: zip) }
                try Task.checkCancellation()
                self?.state = .preparing
                let install = Task.detached(priority: .userInitiated) { try Self.install(zip: zip) }
                try await withTaskCancellationHandler {
                    try await install.value
                } onCancel: {
                    install.cancel()
                }
                try Task.checkCancellation()
                _ = try await self?.engine()
                try Task.checkCancellation()
                self?.state = .ready
            } catch is CancellationError {
                guard self?.downloadGeneration == generation else { return }
                self?.state = .notInstalled
            } catch {
                guard !Task.isCancelled else { return }
                self?.state = .failed(error.localizedDescription)
            }
        }
    }

    /// Retries a failed or uninstalled Natural Voice download.
    public func retry() {
        download()
    }

    public func cancelDownload() {
        downloadGeneration &+= 1
        job?.cancel()
        job = nil
        state = .notInstalled
    }

    /// Deletes the installed model to free its space.
    public func remove() {
        downloadGeneration &+= 1
        job?.cancel()
        job = nil
        loading?.cancel()
        loading = nil
        if let removeOverride {
            removeOverride()
        } else {
            try? FileManager.default.removeItem(at: PhononModels.defaultDirectory)
        }
        state = .notInstalled
    }

    /// Loads the model once (compiling it for this device on first use) and shares the instance.
    func engine() async throws -> Phonon {
        if let loading { return try await loading.value }
        let task = Task.detached(priority: .userInitiated) {
            try await Phonon.load(models: PhononModels.defaultDirectory, language: .english)
        }
        loading = task
        do {
            return try await task.value
        } catch {
            loading = nil
            throw error
        }
    }

    /// Starts loading in the background so the first sentence doesn't wait on it.
    func warmUp() {
        guard isInstalled, loading == nil else { return }
        Task { _ = try? await engine() }
    }

    // MARK: - Download

    private nonisolated static func fetch(progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("phonon-\(UUID().uuidString).zip")
        let box = TaskBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<URL, Error>) in
                let task = URLSession.shared.downloadTask(with: modelURL) { tmp, response, error in
                    box.observation = nil
                    if let error { return cont.resume(throwing: (error as? URLError)?.code == .cancelled ? CancellationError() : error) }
                    guard let tmp, (response as? HTTPURLResponse)?.statusCode == 200 else {
                        return cont.resume(throwing: NaturalVoiceError("The voice download failed. Try again later."))
                    }
                    do {
                        try FileManager.default.moveItem(at: tmp, to: dest)
                        cont.resume(returning: dest)
                    } catch {
                        cont.resume(throwing: error)
                    }
                }
                box.observation = task.progress.observe(\.fractionCompleted) { p, _ in progress(p.fractionCompleted) }
                box.register(task)
                task.resume()
            }
        } onCancel: {
            box.cancel()
        }
    }

    /// Verifies the zip against the pinned hash, unpacks it and installs it where `Phonon.load` expects it.
    private nonisolated static func install(zip: URL) throws {
        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appendingPathComponent("phonon-\(UUID().uuidString)")
        defer {
            try? fm.removeItem(at: staging)
        }
        guard try sha256(of: zip) == modelSHA256 else {
            throw NaturalVoiceError("The downloaded voice was damaged. Try again.")
        }
        try Task.checkCancellation()
        try fm.unzipItem(at: zip, to: staging)
        guard let bundle = try fm.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil)
            .first(where: { fm.fileExists(atPath: $0.appendingPathComponent("bundle.json").path) }) else {
            throw NaturalVoiceError("The downloaded voice is incomplete. Try again.")
        }
        try Task.checkCancellation()
        _ = try PhononModels.install(bundled: bundle)
    }

    nonisolated static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

struct NaturalVoiceError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Holds the download task and its progress observation across the continuation and cancellation handler.
private final class TaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDownloadTask?
    private var cancelled = false
    var observation: NSKeyValueObservation?

    func register(_ task: URLSessionDownloadTask) {
        let alreadyCancelled = lock.withLock {
            self.task = task
            return cancelled
        }
        if alreadyCancelled { task.cancel() }
    }

    func cancel() {
        let active = lock.withLock {
            cancelled = true
            return task
        }
        active?.cancel()
    }
}

/// Speaks one sentence at a time with Phonon, with pause, resume and a pitch-preserving speed control,
/// matching the AVSpeechSynthesizer bridge's contract: `onFinish` fires once the sentence has played.
@MainActor
final class PhononSpeaker {
    var onFinish: (@MainActor () -> Void)?
    /// Whether the current sentence belongs to this speaker (so pause/resume go here, not to Apple's).
    private(set) var isCurrent = false

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let timePitch = AVAudioUnitTimePitch()
    private let format = AVAudioFormat(standardFormatWithSampleRate: Phonon.sampleRate, channels: 1)!
    private var generation: UInt64 = 0
    /// Paused before the engine had started (first-use compile): don't let the start undo it.
    private var paused = false
    private var task: Task<Void, Never>?

    init() {
        engine.attach(player)
        engine.attach(timePitch)
        engine.connect(player, to: timePitch, format: format)
        engine.connect(timePitch, to: engine.mainMixerNode, format: format)
    }

    func speak(_ text: String, speed: Float, voiceID: String) {
        stop()
        isCurrent = true
        paused = false
        generation &+= 1
        let gen = generation
        timePitch.rate = speed
        task = Task { [weak self] in
            do {
                let tts = try await NaturalVoice.shared.engine()
                let voice = NaturalVoice.phononVoice(voiceID)
                if tts.voice != voice, tts.voices.contains(voice) { try await tts.setVoice(voice) }
                guard let self, gen == self.generation else { return }
                try self.startEngineIfNeeded()
                if !self.paused { self.player.play() }
                for try await chunk in tts.stream(text) {
                    guard gen == self.generation else { return }
                    self.schedule(chunk, gen: nil)
                }
                guard gen == self.generation, !Task.isCancelled else { return }
                // A short silence closes the sentence; its played-back callback marks the end of the audio.
                self.schedule([Float](repeating: 0, count: 1200), gen: gen)
            } catch {
                // Skip a sentence that fails rather than stalling the whole read.
                guard let self, gen == self.generation, !(error is CancellationError) else { return }
                self.finish(gen)
            }
        }
    }

    func pause() -> Bool {
        guard isCurrent else { return false }
        paused = true
        player.pause()
        return true
    }

    func resume() -> Bool {
        guard isCurrent, engine.isRunning else { return false }
        paused = false
        player.play()
        return true
    }

    func stop() {
        generation &+= 1
        isCurrent = false
        task?.cancel()
        task = nil
        player.stop()
    }

    private func startEngineIfNeeded() throws {
        if !engine.isRunning { try engine.start() }
    }

    private func schedule(_ samples: [Float], gen: UInt64?) {
        guard !samples.isEmpty,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else { return }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        guard let gen else {
            player.scheduleBuffer(buffer)
            return
        }
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack, completionHandler: Self.playedBack(self, gen))
    }

    /// Nonisolated on purpose: AVAudioPlayerNode calls this on its own thread, and a closure made in this
    /// @MainActor class would trap there (the Now Playing artwork crash, build 17).
    private nonisolated static func playedBack(_ speaker: PhononSpeaker, _ gen: UInt64) -> @Sendable (AVAudioPlayerNodeCompletionCallbackType) -> Void {
        { [weak speaker] _ in Task { @MainActor in speaker?.finish(gen) } }
    }

    private func finish(_ gen: UInt64) {
        guard gen == generation, isCurrent else { return }
        isCurrent = false
        onFinish?()
    }
}
