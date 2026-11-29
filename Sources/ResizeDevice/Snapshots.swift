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
    public static func state(mounted: [String], root: String? = nil, boot: String? = nil, report: APFSSnapshotReport?,
                             minimumBytes: Int64?, allocatedBytes: Int64? = nil) -> SystemSnapshot? {
        if let update = running(mounted: mounted, root: root, boot: boot), root?.isEmpty != false {
            guard let report, let (volume, snapshot) = located(update, in: report) else {
                return SystemSnapshot(name: update, present: true, removable: false)
            }
            return SystemSnapshot(name: update, present: true, removable: !snapshot.isRootTo && !snapshot.isRevertTo,
                                  heldBytes: heldBytes(by: snapshot, in: volume, report: report, minimumBytes: minimumBytes,
                                                       allocatedBytes: allocatedBytes))
        }
        if let root = running(mounted: mounted, root: root, boot: boot) {
            let held = report.flatMap { report in
                located(root, in: report).flatMap { heldBytes(by: $0.1, in: $0.0, report: report, minimumBytes: minimumBytes, allocatedBytes: allocatedBytes) }
            }
            return SystemSnapshot(name: root, present: true, removable: false, heldBytes: held, mountedAsSystem: true)
        }
        guard mounted.contains(name) else {
            if mounted.contains(where: { $0.hasPrefix(SystemSnapshot.updatePrefix) }) { return nil }
            return SystemSnapshot(name: name, present: false, removable: false)
        }
        guard let report else { return SystemSnapshot(name: name, present: true, removable: false) }
        guard let (volume, snapshot) = located(name, in: report) else {
            return SystemSnapshot(name: name, present: true, removable: false)
        }
        let removable = !snapshot.isRootTo && !snapshot.isRevertTo
        return SystemSnapshot(name: name, present: true, removable: removable,
                              heldBytes: heldBytes(by: snapshot, in: volume, report: report, minimumBytes: minimumBytes,
                                                   allocatedBytes: allocatedBytes))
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
    /// uses (`allocatedBytes`), packed from the start: a shrink moves live data
    /// down, so the highest live block is no limit. Counting it was the error
    /// that put orig-fs at 0.1 GB on a J86 where removing it lowered iOS's
    /// minimum from 31.75 to 17.34 GB (resize-apfs#11). Without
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
        let used: UInt64? = allocatedBytes.map { UInt64(max(0, $0) / report.blockSize) } ?? live.max()
        guard let rest = (snapshots + [used ?? 0]).max(), rest > 0 else { return nil }
        guard snapshot.effectiveTidemarkBlock > rest else { return 0 }
        let without = APFSSnapshotReport.estimateMinimumBytes(tidemarkBlocks: Int64(rest), totalBlocks: report.blockCount,
                                                             blockSize: report.blockSize, maxFileSystems: report.maxFileSystems)
        return max(0, minimumBytes - without)
    }

    /// The on-disk report for the container in `inspection`'s APFS partition.
    public static func report(_ source: DeviceSource, _ inspection: DeviceInspection) throws -> APFSSnapshotReport {
        let disk = try RawDisk(source)
        let partition = inspection.layout.apfs
        let bytes = partition.blocks * disk.sectorSize
        return try APFSSnapshotReport.capture(partitionBytes: bytes) { offset, length in
            guard offset >= 0, offset <= bytes - Int64(length) else { throw ResizeError("APFS metadata exceeds its backing partition.") }
            return try disk.read(partition.firstLBA * disk.sectorSize + offset, length)
        }
    }

    /// Sets orig-fs's state and the list of every volume's snapshots on a fresh
    /// inspection; leaves both nil where there is nothing to manage.
    public static func fill(_ source: DeviceSource, _ inspection: inout DeviceInspection) {
        inspection.layout.systemSnapshot = nil
        inspection.layout.snapshotVolumes = nil
        guard applicable, !source.isFixture, let names = mounted() else { return }
        let report = try? report(source, inspection)
        let minimum = inspection.layout.minimumContainerBytes, used = inspection.layout.allocatedBytes
        inspection.layout.systemSnapshot = state(mounted: names, root: rootSnapshot(), boot: bootSnapshot(), report: report, minimumBytes: minimum, allocatedBytes: used)
        inspection.layout.snapshotVolumes = report.map { volumes($0, minimumBytes: minimum, allocatedBytes: used) }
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
