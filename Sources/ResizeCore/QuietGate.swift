import Foundation

/// What the disk has done so far, as far as it can be read without touching
/// it: the block driver's write counters (IOKit, IOBlockStorageDriver
/// "Statistics") and the free blocks of the data volume (statfs). Either part
/// is nil when it cannot be read.
public struct DiskActivity: Equatable, Sendable {
    public var writeBytes: UInt64?
    public var writeOperations: UInt64?
    public var freeBlocks: UInt64?
    public init(writeBytes: UInt64?, writeOperations: UInt64?, freeBlocks: UInt64?) {
        self.writeBytes = writeBytes; self.writeOperations = writeOperations; self.freeBlocks = freeBlocks
    }
}

/// Waits before an APFS call until iOS has left the disk alone.
///
/// An APFS resize call deadlocked iPadOS 15 on a J81 (tools#283, ricktav's
/// panic): the call held an APFS lock and waited for the storage driver's
/// workloop, while that workloop was finishing an earlier file write that
/// needed the same lock; the watchdog restarted the iPad about 93 s later. It
/// happened 17 to 35 s after boot, while iPadOS was still writing its startup
/// state, whatever the step's size. So no call starts until the system has run
/// `minimumUptime` and the disk has seen no write for `quietSeconds`; after
/// `maximumWait` the call goes ahead anyway (a disk that never goes quiet must
/// not hold the split forever), and the caller logs that.
public enum QuietGate {
    public static let minimumUptime: Double = 180
    public static let quietSeconds: Double = 45
    public static let maximumWait: Double = 600
    public static let pollSeconds: Double = 1

    public enum Outcome: Equatable, Sendable {
        /// The disk was quiet; `waited` seconds.
        case quiet(waited: Double)
        /// It never was, within `maximumWait`.
        case timedOut(waited: Double)
        /// `cancelled` asked to end the wait (the user stopped the shrink).
        case cancelled(waited: Double)
    }

    /// Polls `sample` every `pollSeconds` until the disk has not changed for
    /// `quietSeconds` and `uptime` is at least `minimumUptime`. `tick` runs at
    /// every poll (the engine confirms its operation is alive there). Every
    /// clock and probe is passed in, so tests run it without waiting.
    public static func wait(uptime: () -> Double,
                            now: () -> Double,
                            sample: () -> DiskActivity,
                            sleep: (Double) -> Void,
                            cancelled: () -> Bool = { false },
                            tick: () -> Void = {}) -> Outcome {
        let start = now()
        var last = sample()
        var quietSince = start
        while true {
            let current = now()
            let waited = current - start
            if cancelled() { return .cancelled(waited: waited) }
            if uptime() >= minimumUptime && current - quietSince >= quietSeconds { return .quiet(waited: waited) }
            if waited >= maximumWait { return .timedOut(waited: waited) }
            tick()
            sleep(pollSeconds)
            let next = sample()
            if next != last { last = next; quietSince = now() }
        }
    }

    /// The log line for an outcome.
    public static func describe(_ outcome: Outcome) -> String {
        switch outcome {
        case .quiet(let waited): return "the disk was quiet after \(Int(waited)) s; starting the APFS call"
        case .timedOut(let waited): return "the disk was still being written after \(Int(waited)) s; starting the APFS call anyway"
        case .cancelled(let waited): return "stopped while waiting \(Int(waited)) s for a quiet disk"
        }
    }
}
