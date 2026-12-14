import Foundation
import Darwin
import ResizeCore
import NativeSystem

/// checkra1n's system snapshot ("orig-fs", iOS 12-14): whether it exists, whether
/// it may be removed, and how much it raises APFS's minimum size.
public enum SystemSnapshots {
    public static let name = "orig-fs"
    public static let mount = "/"

    /// Only iOS 12-14 on a real disk: iOS 15 and later boot from a sealed system
    /// snapshot, which is never offered; fixtures and the Mac never have one.
    public static var applicable: Bool {
        #if os(iOS)
        return ProcessInfo.processInfo.operatingSystemVersion.majorVersion < 15
        #else
        return false
        #endif
    }

    /// The snapshots the mounted system volume lists, or nil when listing fails.
    public static func mounted() -> [String]? {
        var buffer = [CChar](repeating: 0, count: 16384)
        guard raf_list_snapshots(mount, &buffer, buffer.count) == 0 else { return nil }
        let names = String(cString: buffer)
        return names.isEmpty ? [] : names.split(separator: "\n").map(String.init)
    }

    /// The snapshot / is mounted from; "" for the live volume, nil when unknown.
    public static func rootSnapshot() -> String? {
        var buffer = [CChar](repeating: 0, count: 1024)
        guard raf_root_snapshot(&buffer, buffer.count) == 0 else { return nil }
        return String(cString: buffer)
    }

    /// The snapshot iOS boots from by its boot data: "com.apple.os.update-" and the
    /// boot manifest hash, as snappy derives it.
    public static func bootSnapshot() -> String? {
        var buffer = [CChar](repeating: 0, count: 512)
        guard raf_boot_manifest_hash(&buffer, buffer.count) == 0 else { return nil }
        let hash = String(cString: buffer)
        return hash.isEmpty ? nil : SystemSnapshot.updatePrefix + hash
    }

    /// Combines the mounted volume's list with the on-disk metadata. Removable only
    /// when both agree it exists on exactly one system volume and neither the
    /// volume's boot (root_to) nor revert (revert_to) marker points at it.
    /// `minimumBytes` is iOS's own minimum query with the snapshot in place;
    /// `allocatedBytes` what the container uses in all. `root`: the snapshot / is
    /// mounted from. iOS runs from it, so it is reported instead of orig-fs, and
    /// never as removable. `boot`: the snapshot the boot data names (`bootSnapshot`).
    /// Where statfs names no snapshot (checkra1n 0.12.4: the live volume is mounted),
    /// that update snapshot is reported instead, and removable now on the same terms
    /// as orig-fs: iOS then boots the live volume, as after a rename to orig-fs.
    /// nil when there is nothing to manage: an update snapshot is listed, but which
    /// one iOS runs from is unknown, and taking orig-fs beside it frees nothing.
    /// `reportNote`: why there is no report, where it could not be read.
    /// `tentative`: the report comes from one read through the buffer cache, which
    /// can give blocks of two transactions together (a checkpoint and an object map
    /// of another one). Where that read could not find the snapshot, it is no verdict:
    /// the snapshot is offered, and the consistent read before removing it decides.
    public static func state(mounted: [String], root: String? = nil, boot: String? = nil, report: APFSSnapshotReport?,
                             reportNote: String? = nil, tentative: Bool = false, minimumBytes: Int64?,
                             allocatedBytes: Int64? = nil) -> SystemSnapshot? {
        if let update = running(mounted: mounted, root: root, boot: boot), root?.isEmpty != false {
            return checked(update, report: report, reportNote: reportNote, tentative: tentative, minimumBytes: minimumBytes,
                           allocatedBytes: allocatedBytes)
        }
        if let root = running(mounted: mounted, root: root, boot: boot) {
            let found = report.flatMap { report in located(root, in: report).map { (report, $0.0, $0.1) } }
            let held = found.flatMap { heldBytes(by: $0.2, in: $0.1, report: $0.0, minimumBytes: minimumBytes, allocatedBytes: allocatedBytes) }
            return SystemSnapshot(name: root, present: true, removable: false, heldBytes: held,
                                  exclusiveBytes: found.flatMap { exclusiveBytes(of: $0.2, report: $0.0) }, mountedAsSystem: true,
                                  reason: "iOS runs from \(root).")
        }
        guard mounted.contains(name) else {
            if mounted.contains(where: { $0.hasPrefix(SystemSnapshot.updatePrefix) }) { return nil }
            return SystemSnapshot(name: name, present: false, removable: false)
        }
        return checked(name, report: report, reportNote: reportNote, tentative: tentative, minimumBytes: minimumBytes,
                       allocatedBytes: allocatedBytes)
    }

    /// A listed snapshot iOS doesn't run from, by the on-disk metadata: removable only
    /// when it is found on one system volume and neither marker points at it; else
    /// `reason` names the one thing that keeps it. `tentative`: as for `state`; a
    /// buffered read that could not find it offers it instead (iPhone 6 Plus, iOS
    /// 12.5.8, orchard#450: "Volume … has no entry in the container object map").
    static func checked(_ snapshotName: String, report: APFSSnapshotReport?, reportNote: String?, tentative: Bool = false,
                        minimumBytes: Int64?, allocatedBytes: Int64?) -> SystemSnapshot {
        guard let report else {
            if tentative { return SystemSnapshot(name: snapshotName, present: true, removable: true) }
            return SystemSnapshot(name: snapshotName, present: true, removable: false,
                                  reason: "Its metadata could not be read: \(reportNote ?? "no report").")
        }
        guard let (volume, snapshot) = located(snapshotName, in: report) else {
            if tentative { return SystemSnapshot(name: snapshotName, present: true, removable: true) }
            let holders = report.volumes.filter { $0.snapshots.contains { $0.name == snapshotName } }.count
            var reason = holders == 0 ? "The on-disk metadata does not list \(snapshotName)"
                                      : "The on-disk metadata lists \(snapshotName) on \(holders) volumes"
            let issues = report.readIssues
            reason += issues.isEmpty ? "." : " (\(issues.joined(separator: "; ")))."
            return SystemSnapshot(name: snapshotName, present: true, removable: false, reason: reason)
        }
        let held = heldBytes(by: snapshot, in: volume, report: report, minimumBytes: minimumBytes, allocatedBytes: allocatedBytes)
        let reason = snapshot.isRootTo ? "iOS boots from \(snapshotName) (the volume's boot marker names it)."
            : snapshot.isRevertTo ? "iOS would revert to \(snapshotName) (the volume's revert marker names it)." : nil
        return SystemSnapshot(name: snapshotName, present: true, removable: reason == nil, heldBytes: held,
                              exclusiveBytes: exclusiveBytes(of: snapshot, report: report), reason: reason)
    }

    /// The bytes only this snapshot uses, where the report counted them.
    static func exclusiveBytes(of snapshot: APFSSnapshotReport.SnapshotDetail, report: APFSSnapshotReport) -> Int64? {
        snapshot.exclusiveBlocks.map { Int64(clamping: $0) * report.blockSize }
    }

    /// The snapshot iOS runs from: the one statfs names for / (palera1n), or else
    /// iOS's update snapshot the boot data names, while the system volume lists it
    /// and no orig-fs. checkra1n 0.12.4 union-mounts the system volume over its
    /// ramdisk, and statfs then gives the device alone ("/dev/disk0s1s1", seen on a
    /// J71 with iOS 12.5.7, resize-apfs#28). That is the state checkra1n's Install
    /// Cydia renames it in, and the snapshot iOS boots from next time either way.
    static func running(mounted: [String], root: String?, boot: String?) -> String? {
        if let root, !root.isEmpty { return root }
        guard let boot, boot.hasPrefix(SystemSnapshot.updatePrefix), mounted.contains(boot),
              !mounted.contains(SystemSnapshot.originalName) else { return nil }
        return boot
    }

    /// The one system volume (or the one volume) holding a snapshot of that name.
    static func located(_ snapshotName: String, in report: APFSSnapshotReport) -> (APFSSnapshotReport.VolumeDetail, APFSSnapshotReport.SnapshotDetail)? {
        let holders = report.volumes.filter { volume in volume.snapshots.contains { $0.name == snapshotName } }
        let system = holders.filter { $0.role == 0x0001 }
        guard let volume = system.count == 1 ? system[0] : (holders.count == 1 ? holders[0] : nil),
              let snapshot = volume.snapshots.first(where: { $0.name == snapshotName }) else { return nil }
        return (volume, snapshot)
    }

    /// iOS's minimum minus the minimum without this snapshot; 0 when it is not
    /// the one that sets the limit; nil when the inputs are incomplete.
    ///
    /// Without it, the limit is the highest block any other snapshot keeps (a
    /// snapshot's blocks stay where they are) and at least what the container
    /// uses without it, packed from the start: a shrink moves live data down, so
    /// the highest live block is no limit. Counting it was the error that put
    /// orig-fs at 0.1 GB on a J86 where removing it lowered iOS's minimum from
    /// 31.75 to 17.34 GB (resize-apfs#11). What the container uses without it is
    /// `allocatedBytes` less the blocks only it uses (`exclusiveBlocks`), which
    /// `allocatedBytes` counts too; where those weren't counted, all of
    /// `allocatedBytes`, which understates what it holds. Without
    /// `allocatedBytes`, the highest live block stands in for it.
    static func heldBytes(by snapshot: APFSSnapshotReport.SnapshotDetail, in volume: APFSSnapshotReport.VolumeDetail,
                          report: APFSSnapshotReport, minimumBytes: Int64?, allocatedBytes: Int64? = nil) -> Int64? {
        guard let minimumBytes, snapshot.parseNote == nil, report.blockSize > 0 else { return nil }
        var snapshots: [UInt64] = [], live: [UInt64] = []
        for candidate in report.volumes {
            guard candidate.parseNote == nil else { return nil }
            live += [candidate.liveExtentMaxBlock, candidate.liveOmapMaxBlock].compactMap { $0 }
            snapshots += candidate.snapshots.filter { !(candidate.fsOID == volume.fsOID && $0.name == snapshot.name) }.map(\.effectiveTidemarkBlock)
        }
        let used: UInt64? = allocatedBytes.map { UInt64(max(0, $0) / report.blockSize) - min(UInt64(max(0, $0) / report.blockSize), snapshot.exclusiveBlocks ?? 0) } ?? live.max()
        guard let rest = (snapshots + [used ?? 0]).max(), rest > 0 else { return nil }
        guard snapshot.effectiveTidemarkBlock > rest else { return 0 }
        let without = APFSSnapshotReport.estimateMinimumBytes(tidemarkBlocks: Int64(rest), totalBlocks: report.blockCount,
                                                             blockSize: report.blockSize, maxFileSystems: report.maxFileSystems)
        return max(0, minimumBytes - without)
    }

    /// True once `listed` says the snapshot is gone, asking up to `attempts` times,
    /// `pause` apart; false if it is still listed after the last.
    static func waitUntilGone(attempts: Int, pause: TimeInterval, sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
                              listed: () -> Bool) -> Bool {
        for attempt in 1...max(1, attempts) {
            if attempt > 1 { sleep(pause) }
            if !listed() { return true }
        }
        return false
    }

    /// The on-disk report for the container in `inspection`'s APFS partition.
    /// `consistent`: read uncached, and again until one read is consistent
    /// (`captureConsistent`); else one read through the buffered block device.
    public static func report(_ source: DeviceSource, _ inspection: DeviceInspection,
                              consistent: Bool = false) throws -> (report: APFSSnapshotReport, attempts: Int) {
        let partition = inspection.layout.apfs
        // The periodic check reads through the buffer cache, as through tools 0.3.20: repeated
        // uncached walks of every snapshot's tree right after start restarted an iPhone 6 Plus
        // on iOS 12.4.8 (tools#204).
        guard consistent else {
            let disk = try RawDisk(source)
            let bytes = partition.blocks * disk.sectorSize
            let report = try APFSSnapshotReport.capture(partitionBytes: bytes) { offset, length in
                guard offset >= 0, offset <= bytes - Int64(length) else { throw ResizeError("APFS metadata exceeds its backing partition.") }
                return try disk.read(partition.firstLBA * disk.sectorSize + offset, length)
            }
            return (report, 1)
        }
        let probe = try RawDisk(source, uncached: true)
        let bytes = partition.blocks * probe.sectorSize
        return try APFSSnapshotReport.captureConsistent(partitionBytes: bytes) {
            let disk = try RawDisk(source, uncached: true)
            return { offset, length in
                guard offset >= 0, offset <= bytes - Int64(length) else { throw ResizeError("APFS metadata exceeds its backing partition.") }
                return try disk.read(partition.firstLBA * disk.sectorSize + offset, length)
            }
        }
    }

    /// Lines for the helper's log: the read, and every volume's snapshots with both
    /// markers and any parse note, enough to tell from the log alone why a snapshot
    /// was or wasn't removable.
    public static func describe(_ outcome: Result<(report: APFSSnapshotReport, attempts: Int), Error>, state: SystemSnapshot?) -> [String] {
        var lines: [String] = []
        switch outcome {
        case .failure(let error):
            lines.append("snapshots: on-disk metadata unreadable: \(error.localizedDescription)")
        case .success(let (report, attempts)):
            lines.append("snapshots: read transaction \(report.transactionID) in \(attempts) attempt\(attempts == 1 ? "" : "s")")
            for volume in report.volumes {
                lines.append("snapshots: volume \(volume.name) (\(volume.roleName)) root_to \(volume.rootToXID) revert_to \(volume.revertToXID)"
                             + (volume.parseNote.map { ", note: \($0)" } ?? ""))
                for snapshot in volume.snapshots {
                    lines.append("snapshots:   \(snapshot.name) xid \(snapshot.xid) boots from \(snapshot.isRootTo) reverts to \(snapshot.isRevertTo)"
                                 + (snapshot.parseNote.map { ", note: \($0)" } ?? ""))
                }
            }
        }
        if let state {
            lines.append("snapshots: \(state.name) present \(state.present) removable \(state.removable)" + (state.reason.map { ": \($0)" } ?? ""))
        }
        return lines
    }

    /// Sets orig-fs's state and the list of every volume's snapshots on a fresh
    /// inspection; leaves both nil where there is nothing to manage.
    /// `log` gets `describe`'s lines. `consistent`: as for `report`.
    public static func fill(_ source: DeviceSource, _ inspection: inout DeviceInspection, consistent: Bool = false,
                            log: ((String) -> Void)? = nil) {
        inspection.layout.systemSnapshot = nil
        inspection.layout.snapshotVolumes = nil
        guard applicable, !source.isFixture, let names = mounted() else { return }
        let outcome = Result { try Self.report(source, inspection, consistent: consistent) }
        let read: APFSSnapshotReport?, note: String?
        switch outcome {
        case .success(let result): read = result.report; note = nil
        case .failure(let error): read = nil; note = error.localizedDescription
        }
        let minimum = inspection.layout.minimumContainerBytes, used = inspection.layout.allocatedBytes
        // A buffered read can mix two transactions (tools#186); it never refuses the
        // snapshot alone, the consistent read before a removal does.
        let snapshot = state(mounted: names, root: rootSnapshot(), boot: bootSnapshot(), report: read, reportNote: note,
                             tentative: !consistent, minimumBytes: minimum, allocatedBytes: used)
        inspection.layout.systemSnapshot = snapshot
        inspection.layout.snapshotVolumes = read.map { volumes($0, minimumBytes: minimum, allocatedBytes: used) }
        if let log { describe(outcome, state: snapshot).forEach(log) }
    }

    /// Every volume and its snapshots, for Technical details.
    public static func volumes(_ report: APFSSnapshotReport, minimumBytes: Int64?, allocatedBytes: Int64? = nil) -> [SnapshotVolume] {
        report.volumes.map { volume in
            SnapshotVolume(volume: volume.name, role: volume.roleName, snapshots: volume.snapshots.map { snapshot in
                SnapshotVolume.Entry(name: snapshot.name, bootsFrom: snapshot.isRootTo, revertsTo: snapshot.isRevertTo,
                                     heldBytes: heldBytes(by: snapshot, in: volume, report: report, minimumBytes: minimumBytes,
                                                          allocatedBytes: allocatedBytes))
            })
        }
    }
}

/// The newest system-snapshot scan the engine holds, by when each began. Every
/// inspection the engine reports carries it, whichever inspection that is: a
/// periodic inspection that lands while a snapshot is removed would otherwise
/// keep the state from before the removal, still "present" with its old size,
/// beside APFS's new minimum (orchard#618).
struct SnapshotScan: Equatable {
    var system: SystemSnapshot?
    var volumes: [SnapshotVolume]?
    /// When the held scan began reading the disk; nil before the first.
    var startedAt: Date?

    /// Takes a scan begun at `startedAt`, unless one begun later is held already: a
    /// periodic scan begun before a removal and done after the removal's own rescan
    /// saw the snapshot still there. True when it was taken.
    @discardableResult
    mutating func offer(system: SystemSnapshot?, volumes: [SnapshotVolume]?, startedAt: Date) -> Bool {
        if let held = self.startedAt, held > startedAt { return false }
        self.system = system; self.volumes = volumes; self.startedAt = startedAt
        return true
    }

    /// Puts the held scan on `layout`, in place of whatever state it carried.
    func apply(to layout: inout StorageLayout) {
        layout.systemSnapshot = system
        layout.snapshotVolumes = volumes
    }
}
