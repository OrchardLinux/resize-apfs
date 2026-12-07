import XCTest
@testable import ResizeCore
@testable import ResizeDevice
import NativeSystem

final class SystemSnapshotTests: XCTestCase {
    private typealias Volume = APFSSnapshotReport.VolumeDetail
    private typealias Snap = APFSSnapshotReport.SnapshotDetail
    // 4 KiB blocks, 32 GB container, as on the iPod touch 6.
    private let blockCount: Int64 = 7_714_844

    private func snap(_ name: String, tidemark: UInt64, rootTo: Bool = false, revertTo: Bool = false, note: String? = nil) -> Snap {
        Snap(name: name, xid: 7, extentrefTreeOID: 1, extentrefTreeType: 0, sblockOID: 2, flags: 0, isRootTo: rootTo, isRevertTo: revertTo,
             extentMinBlock: 1, extentMaxBlock: tidemark, treeNodeMaxBlock: nil, treeNodeCount: 1, effectiveTidemarkBlock: tidemark,
             effectiveTidemarkBytes: Int64(tidemark) * 4096, estimatedMinimumBytes: 0, parseNote: note)
    }
    private func volume(_ name: String, role: UInt16, oid: UInt64, live: UInt64, snapshots: [Snap]) -> Volume {
        Volume(index: Int(oid), fsOID: oid, name: name, uuid: UUID(), role: role, roleName: "", allocatedBlocks: 1, numSnapshots: UInt64(snapshots.count),
               rootToXID: 0, revertToXID: 0, omapMostRecentSnapXID: 0, liveExtentMinBlock: 1, liveExtentMaxBlock: live,
               snapshotOmapMaxBlock: nil, liveOmapMaxBlock: live, snapshots: snapshots, parseNote: nil)
    }
    private func report(_ volumes: [Volume]) -> APFSSnapshotReport {
        APFSSnapshotReport(containerID: UUID(), transactionID: 1, blockSize: 4096, blockCount: blockCount, maxFileSystems: 100,
                           alignmentBlocks: 256, maxSnapshotTidemarkBlock: 0, maxSnapshotTidemarkBytes: 0, estimatedSnapshotMinimumBytes: nil,
                           pinningVolume: nil, pinningSnapshot: nil, volumes: volumes)
    }
    private let minimum: Int64 = 29_600_000_000

    /// orig-fs's state where the volume lists it (never nil then).
    private func originalState(mounted: [String] = ["orig-fs"], report: APFSSnapshotReport?, minimumBytes: Int64?,
                               allocatedBytes: Int64? = nil) throws -> SystemSnapshot {
        try XCTUnwrap(SystemSnapshots.state(mounted: mounted, report: report, minimumBytes: minimumBytes, allocatedBytes: allocatedBytes))
    }

    func testAbsentWhenTheMountedVolumeDoesNotListIt() {
        XCTAssertEqual(SystemSnapshots.state(mounted: [], report: nil, minimumBytes: minimum), SystemSnapshot(present: false, removable: false))
    }

    /// checkra1n 0.12.4 on a J71 with iOS 12.5.7 (resize-apfs#28): the system volume
    /// is union-mounted over checkra1n's ramdisk and statfs gives "/dev/disk0s1s1"
    /// without a snapshot name. The update snapshot the boot data names is then the
    /// one offered, for removal in place (iOS runs from the live volume, so nothing
    /// needs a restart), and orig-fs is never offered to take beside it.
    func testTheUpdateSnapshotTheBootDataNamesIsRemovableWhenStatfsNamesNone() throws {
        let update = SystemSnapshot.updatePrefix + "3AED434B"
        let r = report([volume("System", role: 1, oid: 1, live: 1_100_000, snapshots: [snap(update, tidemark: 3_870_000)]),
                        volume("Data", role: 0x40, oid: 2, live: 1_000_000, snapshots: [])])
        let state = try XCTUnwrap(SystemSnapshots.state(mounted: [update], root: "", boot: update, report: r, minimumBytes: 15_860_760_576,
                                                        allocatedBytes: 4_300_000_000))
        XCTAssertEqual(state.name, update)
        XCTAssertFalse(state.renamable)
        XCTAssertTrue(state.removable)
        XCTAssertTrue(state.isUpdate)
        XCTAssertGreaterThan(try XCTUnwrap(state.heldBytes), 0)
        // Marked as what iOS boots from or reverts to: never removed.
        for (rootTo, revertTo) in [(true, false), (false, true)] {
            let marked = report([volume("System", role: 1, oid: 1, live: 1_100_000, snapshots: [snap(update, tidemark: 3_870_000, rootTo: rootTo, revertTo: revertTo)])])
            XCTAssertEqual(SystemSnapshots.state(mounted: [update], root: "", boot: update, report: marked, minimumBytes: minimum)?.removable, false)
        }
        // Without the on-disk metadata it is reported, but not removable.
        XCTAssertEqual(SystemSnapshots.state(mounted: [update], root: "", boot: update, report: nil, minimumBytes: minimum)?.removable, false)
        // Unknown boot data, or boot data naming another snapshot: nothing is offered.
        XCTAssertNil(SystemSnapshots.state(mounted: [update], root: "", boot: nil, report: r, minimumBytes: minimum))
        XCTAssertNil(SystemSnapshots.state(mounted: [update], root: "", boot: SystemSnapshot.updatePrefix + "0000", report: r, minimumBytes: minimum))
        // Already renamed: orig-fs is what the app manages, as before.
        XCTAssertEqual(SystemSnapshots.state(mounted: [update, "orig-fs"], root: "", boot: update, report: nil, minimumBytes: minimum)?.name, "orig-fs")
        // Not an update snapshot: never renamed.
        XCTAssertNil(SystemSnapshots.running(mounted: ["other"], root: "", boot: "other"))
    }

    /// A stock checkra1n boot (resize-apfs#28): / is mounted from iOS's update
    /// snapshot, the only one. It is reported with the space it holds, offered for
    /// renaming, never as removable, and never as missing orig-fs to take again.
    func testTheSnapshotIOSRunsFromIsOfferedForRenamingOnly() throws {
        let update = SystemSnapshot.updatePrefix + "3AED434B"
        let r = report([volume("System", role: 1, oid: 1, live: 4_700_000, snapshots: [snap(update, tidemark: 7_200_000)]),
                        volume("Data", role: 0x40, oid: 2, live: 4_600_000, snapshots: [])])
        let state = try XCTUnwrap(SystemSnapshots.state(mounted: [update], root: update, report: r, minimumBytes: minimum))
        XCTAssertEqual(state.name, update)
        XCTAssertTrue(state.present)
        XCTAssertFalse(state.removable)
        XCTAssertEqual(state.mountedAsSystem, true)
        XCTAssertTrue(state.renamable)
        XCTAssertGreaterThan(try XCTUnwrap(state.heldBytes), 9_000_000_000)
        // The live volume with an update snapshot whose role is unknown: nothing to offer.
        XCTAssertNil(SystemSnapshots.state(mounted: [update], root: "", report: r, minimumBytes: minimum))
        // Only iOS's own update snapshot is renamed, and not twice.
        XCTAssertFalse(SystemSnapshot(name: "orig-fs", present: true, removable: false, mountedAsSystem: true).renamable)
        XCTAssertFalse(SystemSnapshot(name: update, present: true, removable: false, mountedAsSystem: true, restartPending: true).renamable)
        XCTAssertFalse(SystemSnapshot(name: update, present: true, removable: false).renamable)
    }

    private func writePlan(_ fstype: String, _ from: String, readOnly: Bool) -> (Int32, String) {
        var device = [CChar](repeating: 0, count: 64)
        let plan = raf_root_write_plan(fstype, from, readOnly ? UInt32(MNT_RDONLY) : 0, &device, device.count)
        return (plan, String(cString: device))
    }

    /// nyg's J71 (checkra1n 0.12.4, resize-apfs#28): rootdev=md0, and the live system
    /// volume union-mounted read-only over it. The rename then remounts that device
    /// writable first, as Odysseyra1n's bootstrap does; a snapshot mount is never
    /// remounted, and nothing else either.
    func testOnlyTheReadOnlyLiveSystemVolumeIsRemounted() {
        XCTAssertEqual(writePlan("apfs", "/dev/disk0s1s1", readOnly: true).0, 1)
        XCTAssertEqual(writePlan("apfs", "/dev/disk0s1s1", readOnly: true).1, "/dev/disk0s1s1")
        XCTAssertEqual(writePlan("apfs", "/dev/disk0s1s1", readOnly: false).0, 0)
        // A snapshot mount: nothing to remount, and never a remount of "" (EPERM is 1,
        // which once read as "remount", resize-apfs#28).
        XCTAssertEqual(writePlan("apfs", "com.apple.os.update-3AED434B@/dev/disk0s1s1", readOnly: true).0, 0)
        XCTAssertEqual(writePlan("apfs", "orig-fs@/dev/disk0s1s1", readOnly: true).0, 0)
        XCTAssertEqual(writePlan("apfs", "orig-fs@/dev/disk0s1s1", readOnly: true).1, "")
        XCTAssertEqual(writePlan("hfs", "/dev/md0", readOnly: true).0, -EINVAL)
        XCTAssertEqual(writePlan("apfs", "/dev/disk2s1", readOnly: true).0, -EINVAL)
        XCTAssertEqual(writePlan("apfs", "/dev/disk0s1s1;x", readOnly: true).0, -EINVAL)
    }

    func testNeverRemovableWithoutOnDiskConfirmation() throws {
        let state = try originalState(report: nil, minimumBytes: minimum)
        XCTAssertTrue(state.present); XCTAssertFalse(state.removable); XCTAssertNil(state.heldBytes)
    }

    func testRevertAndBootTargetsAreNeverRemovable() throws {
        for (rootTo, revertTo) in [(false, true), (true, false)] {
            let r = report([volume("System", role: 1, oid: 1, live: 4_700_000, snapshots: [snap("orig-fs", tidemark: 7_200_000, rootTo: rootTo, revertTo: revertTo)])])
            XCTAssertFalse(try originalState(report: r, minimumBytes: minimum).removable)
        }
    }

    func testAmbiguousVolumesAreNeverRemovable() throws {
        let r = report([volume("A", role: 0, oid: 1, live: 1, snapshots: [snap("orig-fs", tidemark: 2)]),
                        volume("B", role: 0, oid: 2, live: 1, snapshots: [snap("orig-fs", tidemark: 2)])])
        XCTAssertFalse(try originalState(report: r, minimumBytes: minimum).removable)
    }

    func testHeldWhenTheSnapshotSetsTheLimit() throws {
        // orig-fs reaches block 7.2 M (29.5 GB), everything else block 4.7 M (19.3 GB).
        let r = report([volume("System", role: 1, oid: 1, live: 4_700_000, snapshots: [snap("orig-fs", tidemark: 7_200_000)]),
                        volume("Data", role: 0x40, oid: 2, live: 4_600_000, snapshots: [])])
        let state = try originalState(report: r, minimumBytes: minimum)
        XCTAssertTrue(state.removable)
        let held = try XCTUnwrap(state.heldBytes)
        let without = APFSSnapshotReport.estimateMinimumBytes(tidemarkBlocks: 4_700_000, totalBlocks: blockCount, blockSize: 4096, maxFileSystems: 100)
        XCTAssertEqual(held, minimum - without)
        XCTAssertGreaterThan(held, 9_000_000_000)
    }

    func testNothingHeldWhenSomethingElseSetsTheLimit() throws {
        let r = report([volume("System", role: 1, oid: 1, live: 7_300_000, snapshots: [snap("orig-fs", tidemark: 7_200_000)])])
        XCTAssertEqual(try originalState(report: r, minimumBytes: minimum).heldBytes, 0)
    }

    func testUnknownAmountWhenTheParseWasIncomplete() throws {
        let r = report([volume("System", role: 1, oid: 1, live: 4_700_000, snapshots: [snap("orig-fs", tidemark: 7_200_000, note: "failed to walk")])])
        let state = try originalState(report: r, minimumBytes: minimum)
        XCTAssertTrue(state.removable)
        XCTAssertNil(state.heldBytes)
    }

    /// The J86 of resize-apfs#11, measured: a 31,999,954,944-byte container,
    /// 16.6 GB in use, live data up to near its end, iOS's minimum 31,750,881,280
    /// bytes, and 17,339,252,736 after removing orig-fs, which therefore held
    /// 14.4 GB. Counting the highest live block put it at 0.1 GB.
    func testLiveDataNearTheEndIsNoLimitBecauseAShrinkMovesIt() throws {
        let blocks: Int64 = 31_999_954_944 / 4096
        let r = APFSSnapshotReport(containerID: UUID(), transactionID: 1, blockSize: 4096, blockCount: blocks, maxFileSystems: 100,
                                   alignmentBlocks: 256, maxSnapshotTidemarkBlock: 0, maxSnapshotTidemarkBytes: 0, estimatedSnapshotMinimumBytes: nil,
                                   pinningVolume: nil, pinningSnapshot: nil,
                                   volumes: [volume("System", role: 1, oid: 1, live: 7_700_000, snapshots: [snap("orig-fs", tidemark: 7_740_000)]),
                                             volume("Data", role: 0x40, oid: 2, live: 7_690_000, snapshots: [])])
        let state = try originalState(report: r, minimumBytes: 31_750_881_280, allocatedBytes: 16_600_000_000)
        let held = try XCTUnwrap(state.heldBytes)
        // Measured 14.41 GB; the estimate packs what is used, so it errs high by
        // what iOS keeps beyond that (0.7 GB here), never toward 0.
        XCTAssertGreaterThan(held, 13_500_000_000)
        XCTAssertLessThan(held, 15_500_000_000)
        // Without what the container uses, the highest live block stands in, as before.
        XCTAssertLessThan(try XCTUnwrap(originalState(report: r, minimumBytes: 31_750_881_280).heldBytes),
                          1_000_000_000)
    }

    func testAnotherSnapshotFurtherOutSetsTheLimitWhateverIsInUse() throws {
        let r = report([volume("System", role: 1, oid: 1, live: 1_000_000, snapshots: [
                            snap("com.apple.os.update-1", tidemark: 7_300_000, rootTo: true), snap("orig-fs", tidemark: 7_200_000)])])
        XCTAssertEqual(try originalState(report: r, minimumBytes: minimum, allocatedBytes: 4_000_000_000).heldBytes, 0)
    }

    /// Perry's case: orig-fs holds little, the booted update snapshot sets the limit.
    /// The list shows every volume's snapshots with their markers and held space.
    func testListShowsEverySnapshotWithMarkersAndHeldSpace() throws {
        let r = report([volume("System", role: 1, oid: 1, live: 4_700_000, snapshots: [
                            snap("com.apple.os.update-8F2A", tidemark: 7_200_000, rootTo: true),
                            snap("orig-fs", tidemark: 4_720_000)]),
                        volume("Data", role: 0, oid: 2, live: 4_600_000, snapshots: [])])
        let volumes = SystemSnapshots.volumes(r, minimumBytes: minimum)
        XCTAssertEqual(volumes.map(\.volume), ["System", "Data"])
        let update = volumes[0].snapshots[0], orig = volumes[0].snapshots[1]
        XCTAssertTrue(update.bootsFrom); XCTAssertFalse(update.revertsTo)
        XCTAssertGreaterThan(try XCTUnwrap(update.heldBytes), 9_000_000_000)
        XCTAssertEqual(orig.heldBytes, 0, "the update snapshot reaches further, so orig-fs sets no limit")
        XCTAssertTrue(volumes[1].snapshots.isEmpty)
        let text = SnapshotVolume.describe(volumes)
        XCTAssertTrue(text.contains("com.apple.os.update-8F2A  boots from  holds "), text)
        XCTAssertTrue(text.contains("orig-fs  -  holds 0 GB"), text)
        XCTAssertTrue(text.contains("Data  (none)"), text)
    }

    // MARK: tools#186: one consistent read, and the one reason a snapshot stays

    /// iPhone 6 Plus, iOS 12.4.8, checkra1n (tools#186): the first read found orig-fs
    /// removable, the check before removing it didn't. Every refusal now says why.
    func testEachRefusalNamesItsOneReason() throws {
        let unread = try originalState(report: nil, minimumBytes: minimum)
        XCTAssertEqual(unread.reason, "Its metadata could not be read: no report.")
        let noted = try XCTUnwrap(SystemSnapshots.state(mounted: ["orig-fs"], report: nil, reportNote: "No consistent read in 4 attempts: x",
                                                        minimumBytes: minimum))
        XCTAssertEqual(noted.reason, "Its metadata could not be read: No consistent read in 4 attempts: x.")
        let boots = report([volume("System", role: 1, oid: 1, live: 1, snapshots: [snap("orig-fs", tidemark: 2, rootTo: true)])])
        XCTAssertEqual(try originalState(report: boots, minimumBytes: minimum).reason, "iOS boots from orig-fs (the volume's boot marker names it).")
        let reverts = report([volume("System", role: 1, oid: 1, live: 1, snapshots: [snap("orig-fs", tidemark: 2, revertTo: true)])])
        XCTAssertEqual(try originalState(report: reverts, minimumBytes: minimum).reason, "iOS would revert to orig-fs (the volume's revert marker names it).")
        var missing = volume("System", role: 1, oid: 1, live: 1, snapshots: [])
        missing.parseNote = "Could not read the snapshot metadata tree."
        XCTAssertEqual(try originalState(report: report([missing]), minimumBytes: minimum).reason,
                       "The on-disk metadata does not list orig-fs (System: Could not read the snapshot metadata tree.).")
        let twice = report([volume("A", role: 0, oid: 1, live: 1, snapshots: [snap("orig-fs", tidemark: 2)]),
                            volume("B", role: 0, oid: 2, live: 1, snapshots: [snap("orig-fs", tidemark: 2)])])
        XCTAssertEqual(try originalState(report: twice, minimumBytes: minimum).reason, "The on-disk metadata lists orig-fs on 2 volumes.")
        let fine = report([volume("System", role: 1, oid: 1, live: 1, snapshots: [snap("orig-fs", tidemark: 2)])])
        let removable = try originalState(report: fine, minimumBytes: minimum)
        XCTAssertTrue(removable.removable); XCTAssertNil(removable.reason)
    }

    func testAReadDuringACommitIsReadAgain() throws {
        var reads: [(UInt64, UInt64)] = [(41, 42), (42, 42)]
        var pauses = 0
        let result = try APFSSnapshotReport.firstConsistent(attempts: 4, pause: 0.25, sleep: { _ in pauses += 1 }) {
            let (before, after) = reads.removeFirst()
            var r = report([])
            r.transactionID = before
            return (before, r, after)
        }
        XCTAssertEqual(result.attempts, 2); XCTAssertEqual(result.report.transactionID, 42); XCTAssertEqual(pauses, 1)
    }

    func testAReadThatParsedPartlyIsReadAgainAndKeptOnlyAsTheLastResort() throws {
        var broken = volume("System", role: 1, oid: 1, live: 1, snapshots: [])
        broken.parseNote = "Could not read the snapshot metadata tree."
        var attempt = 0
        let partial = try APFSSnapshotReport.firstConsistent(attempts: 3, pause: 0, sleep: { _ in }) {
            attempt += 1
            return (1, report([broken]), 1)
        }
        XCTAssertEqual(attempt, 3); XCTAssertEqual(partial.attempts, 3); XCTAssertEqual(partial.report.readIssues.count, 1)
        attempt = 0
        let whole = try APFSSnapshotReport.firstConsistent(attempts: 3, pause: 0, sleep: { _ in }) {
            attempt += 1
            return (1, attempt == 1 ? report([broken]) : report([]), 1)
        }
        XCTAssertEqual(whole.attempts, 2); XCTAssertTrue(whole.report.readIssues.isEmpty)
    }

    func testNoConsistentReadThrowsTheLastReason() {
        XCTAssertThrowsError(try APFSSnapshotReport.firstConsistent(attempts: 2, pause: 0, sleep: { _ in }) {
            var r = report([]); r.transactionID = 5
            return (5, r, 6)
        }) { error in
            XCTAssertEqual(error.localizedDescription, "No consistent read in 2 attempts: the container committed transaction 6 while transaction 5 was read")
        }
    }

    func testTheLogShowsEverySnapshotsMarkersAndNotes() {
        var system = volume("System", role: 1, oid: 1, live: 1, snapshots: [snap("orig-fs", tidemark: 2, revertTo: true),
                                                                          snap("com.apple.os.update-8F2A", tidemark: 3, note: "failed to walk snapshot extentref_tree")])
        system.roleName = "System"; system.revertToXID = 7
        let r = report([system])
        let state = SystemSnapshots.state(mounted: ["orig-fs"], report: r, minimumBytes: minimum)
        let lines = SystemSnapshots.describe(.success((r, 2)), state: state)
        XCTAssertEqual(lines, [
            "snapshots: read transaction 1 in 2 attempts",
            "snapshots: volume System (System) root_to 0 revert_to 7",
            "snapshots:   orig-fs xid 7 boots from false reverts to true",
            "snapshots:   com.apple.os.update-8F2A xid 7 boots from false reverts to false, note: failed to walk snapshot extentref_tree",
            "snapshots: orig-fs present true removable false: iOS would revert to orig-fs (the volume's revert marker names it).",
        ])
        XCTAssertEqual(SystemSnapshots.describe(.failure(ResizeError("bad")), state: nil), ["snapshots: on-disk metadata unreadable: bad"])
    }
}
