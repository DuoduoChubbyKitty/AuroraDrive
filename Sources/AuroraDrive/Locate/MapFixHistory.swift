// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// Post-processing of already projected map positions. Re-reading a sample never
/// confirms a relocation or refreshes the age of the last accepted position.
struct MapFixHistory<Value> {
    struct Fix {
        let x: Double
        let y: Double
        let time: TimeInterval
        let value: Value

        func isNear(_ other: Fix, within window: TimeInterval) -> Bool {
            let dt = time - other.time
            guard dt > 0, dt <= window else { return false }
            // 100 px is the map's existing jump threshold. Allow sustained travel
            // at up to ~91 m/s when updates follow the slower 15 s cadence.
            return hypot(x - other.x, y - other.y) <= max(100, 150 * dt)
        }
    }

    private(set) var accepted: Fix?
    private var lastSeen: TimeInterval?
    private var candidate: Fix?
    private var confirmations = 0

    static func inBounds(x: Double, y: Double) -> Bool {
        x >= 0 && x < 13_056 && y >= 0 && y < 13_056
    }

    mutating func observe(_ value: Value, x: Double, y: Double, at time: TimeInterval,
                          window: TimeInterval) {
        guard time.isFinite, time > (lastSeen ?? -.infinity) else { return }
        lastSeen = time
        guard Self.inBounds(x: x, y: y) else {
            candidate = nil
            confirmations = 0
            return
        }
        let next = Fix(x: x, y: y, time: time, value: value)
        if let accepted, hypot(x - accepted.x, y - accepted.y) > 100,
           candidate != nil || !next.isNear(accepted, within: window) {
            if let candidate, next.isNear(candidate, within: window) {
                confirmations += 1
            } else {
                confirmations = 1
            }
            candidate = next
            guard confirmations >= 3 else { return }
        }
        accepted = next
        candidate = nil
        confirmations = 0
    }
}
