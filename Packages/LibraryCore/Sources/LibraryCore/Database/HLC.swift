// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import Synchronization

/// Hybrid logical clock. Strings sort lexicographically in causal order:
/// `<unix ms, 15 digits>-<counter, 4 hex>-<deviceId>`.
public final class HLC: Sendable {
    public let deviceId: String
    private let wallClock: @Sendable () -> Int64
    private let state = Mutex<(ms: Int64, counter: Int)>((0, 0))

    public init(deviceId: String, wallClock: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }) {
        self.deviceId = deviceId
        self.wallClock = wallClock
    }

    /// A new timestamp, strictly greater than every one this clock issued or received.
    public func now() -> String {
        let wall = wallClock()
        let (ms, counter) = state.withLock { s in
            if wall > s.ms { s = (wall, 0) } else { s.counter += 1 }
            if s.counter > 0xFFFF { s = (s.ms + 1, 0) } // counter exhausted: borrow from the future
            return s
        }
        return Self.format(ms: ms, counter: counter, deviceId: deviceId)
    }

    /// Fold in a timestamp received from another device so the next `now()` sorts after it.
    /// Malformed input is ignored (it comes from the network).
    public func receive(_ remote: String) {
        guard let (rms, rcounter) = Self.parse(remote) else { return }
        state.withLock { s in
            if rms > s.ms || (rms == s.ms && rcounter > s.counter) { s = (rms, rcounter) }
        }
    }

    static func format(ms: Int64, counter: Int, deviceId: String) -> String {
        let msPart = String(ms)
        let hex = String(counter, radix: 16)
        return String(repeating: "0", count: max(0, 15 - msPart.count)) + msPart + "-"
            + String(repeating: "0", count: max(0, 4 - hex.count)) + hex + "-" + deviceId
    }

    static func parse(_ s: String) -> (Int64, Int)? {
        let parts = s.split(separator: "-", maxSplits: 2)
        guard parts.count == 3, parts[0].count == 15, parts[1].count == 4,
              let ms = Int64(parts[0]), let c = Int(parts[1], radix: 16) else { return nil }
        return (ms, c)
    }
}
