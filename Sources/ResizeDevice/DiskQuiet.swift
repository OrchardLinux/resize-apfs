import Foundation
import Darwin
import ResizeCore
import NativeSystem

/// Reads how much iOS has written, without touching the disk (QuietGate).
enum DiskQuiet {
    /// The data volume, whose free blocks change with every file iOS writes.
    static let dataVolume = "/private/var"

    static func sample() -> DiskActivity {
        var bytes: UInt64 = 0, operations: UInt64 = 0
        let counted = raf_disk_write_totals(&bytes, &operations) == 0
        var info = statfs()
        let free = statfs(dataVolume, &info) == 0 ? UInt64(info.f_bfree) : nil
        return DiskActivity(writeBytes: counted ? bytes : nil, writeOperations: counted ? operations : nil, freeBlocks: free)
    }

    /// Seconds since the system started (not counting sleep, which a split never has).
    static func uptime() -> Double { ProcessInfo.processInfo.systemUptime }
}
