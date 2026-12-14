import XCTest
@testable import ResizeCore
@testable import ResizeDevice

/// The blocks only a snapshot uses, counted from a constructed APFS container:
/// its extent reference tree's new extents less what the live file system's
/// file extents share.
final class SnapshotExclusiveTests: XCTestCase {
    private let block = 4096
    private let xid: UInt64 = 90
    private let snapXID: UInt64 = 5

    // MARK: Building blocks

    private func header(_ data: inout Data, oid: UInt64, xid: UInt64, type: UInt32) {
        data.put64(oid, at: 8); data.put64(xid, at: 16); data.put32(type, at: 24)
    }

    private func put16(_ data: inout Data, _ value: UInt16, at offset: Int) {
        data[offset] = UInt8(value & 0xff); data[offset + 1] = UInt8(value >> 8)
    }

    /// A B-tree node: fixed (key, value) sizes or variable, root (with its
    /// btree_info at the end) or not, leaf or index.
    private func node(oid: UInt64, entries: [(key: Data, val: Data)], leaf: Bool, root: Bool, fixed: (Int, Int)? = nil) -> Data {
        var data = Data(count: block)
        header(&data, oid: oid, xid: xid, type: root ? 0x40000002 : 0x40000003)
        let flags: UInt16 = (root ? 1 : 0) | (leaf ? 2 : 0) | (fixed != nil ? 4 : 0)
        put16(&data, flags, at: 32); put16(&data, leaf ? 0 : 1, at: 34); data.put32(UInt32(entries.count), at: 36)
        let tocEntry = fixed != nil ? 4 : 8
        let tocLen = entries.count * tocEntry
        put16(&data, 0, at: 40); put16(&data, UInt16(tocLen), at: 42)
        let keyBase = 56 + tocLen
        let valEnd = root ? block - 40 : block
        var keyAt = 0, valAt = 0
        for (index, entry) in entries.enumerated() {
            data.replaceSubrange((keyBase + keyAt)..<(keyBase + keyAt + entry.key.count), with: entry.key)
            valAt += entry.val.count
            data.replaceSubrange((valEnd - valAt)..<(valEnd - valAt + entry.val.count), with: entry.val)
            let toc = 56 + index * tocEntry
            if fixed != nil {
                put16(&data, UInt16(keyAt), at: toc); put16(&data, UInt16(valAt), at: toc + 2)
            } else {
                put16(&data, UInt16(keyAt), at: toc); put16(&data, UInt16(entry.key.count), at: toc + 2)
                put16(&data, UInt16(valAt), at: toc + 4); put16(&data, UInt16(entry.val.count), at: toc + 6)
            }
            keyAt += entry.key.count
        }
        if root {
            let info = block - 40
            data.put32(UInt32(block), at: info + 4)
            if let (k, v) = fixed { data.put32(UInt32(k), at: info + 8); data.put32(UInt32(v), at: info + 12) }
        }
        return DiskFixture.seal(data)
    }

    private func le(_ values: UInt64...) -> Data {
        var data = Data(count: values.count * 8)
        for (index, value) in values.enumerated() { data.put64(value, at: index * 8) }
        return data
    }

    /// An object map entry: (oid, xid) → (flags, size, paddr).
    private func omapEntry(oid: UInt64, xid: UInt64, paddr: UInt64) -> (key: Data, val: Data) {
        var val = Data(count: 16)
        val.put32(0, at: 0); val.put32(UInt32(block), at: 4); val.put64(paddr, at: 8)
        return (le(oid, xid), val)
    }

    /// j_phys_ext: key paddr (type 2), value len_and_kind, owner, refcnt.
    private func physExtent(_ start: UInt64, _ blocks: UInt64, kind: UInt64) -> (key: Data, val: Data) {
        var val = Data(count: 20)
        val.put64(kind << 60 | blocks, at: 0); val.put64(77, at: 8); val.put32(1, at: 16)
        return (le(2 << 60 | start), val)
    }

    /// j_file_extent: key (object, type 8) and logical address; value length
    /// in bytes, first block, crypto id.
    private func fileExtent(object: UInt64, logical: UInt64, start: UInt64, blocks: UInt64) -> (key: Data, val: Data) {
        (le(8 << 60 | object, logical), le(blocks * UInt64(block), start, 0))
    }

    /// The container: one system volume with `snapshots` (name, xid), the
    /// youngest's extent reference tree holding new extents at 1000 (100
    /// blocks) and 2000 (50), and an update at 3000; the live file system's
    /// tree, two levels through the volume's object map, references 1000+40
    /// and 2040+5 of them, plus a hole and its own data at 5000.
    /// `unresolvable`: one child of the live tree has no object map entry.
    /// `staleContainerMap`: the container object map's node as an older transaction
    /// left it, before the volume was added, as a buffered read can return it next
    /// to the newest checkpoint.
    private func container(snapshots: [(String, UInt64)], unresolvable: Bool = false,
                           staleContainerMap: Bool = false) -> (Int64, GPTImage.Reader) {
        let blocks: UInt64 = 262_144
        var objects: [UInt64: Data] = [:]
        var nxsb = Data(count: block)
        header(&nxsb, oid: 1, xid: xid, type: 0x80000001)
        nxsb.replaceSubrange(32..<36, with: "NXSB".utf8); nxsb.put32(UInt32(block), at: 36); nxsb.put64(blocks, at: 40)
        let uuid = UUID().uuid
        nxsb.replaceSubrange(72..<88, with: withUnsafeBytes(of: uuid) { Data($0) })
        nxsb.put32(8, at: 104); nxsb.put64(1, at: 112)
        nxsb.put64(20, at: 160)            // container object map
        nxsb.put32(1, at: 180)             // max file systems
        nxsb.put64(1026, at: 184)          // the volume
        objects[0] = DiskFixture.seal(nxsb)
        var map = Data(count: block)
        header(&map, oid: 2, xid: xid, type: 0x4000000c)
        map.put32(1, at: 32)
        objects[1] = DiskFixture.seal(map)
        var omap = Data(count: block)
        header(&omap, oid: 20, xid: xid, type: 0x4000000b); omap.put64(21, at: 48)
        objects[20] = DiskFixture.seal(omap)
        objects[21] = node(oid: 21, entries: [omapEntry(oid: staleContainerMap ? 1024 : 1026, xid: xid, paddr: 30)],
                           leaf: true, root: true, fixed: (16, 16))

        var apsb = Data(count: block)
        header(&apsb, oid: 1026, xid: xid, type: 0x0000000d)
        apsb.replaceSubrange(32..<36, with: "APSB".utf8)
        apsb.put64(120_000, at: 88)
        apsb.put32(0x00000002, at: 116)    // root tree: virtual
        apsb.put32(0x40000002, at: 120)    // extent reference trees: physical
        apsb.put32(0x40000002, at: 124)    // snapshot metadata tree: physical
        apsb.put64(31, at: 128); apsb.put64(1028, at: 136); apsb.put64(40, at: 144); apsb.put64(41, at: 152)
        apsb.put64(UInt64(snapshots.count), at: 216)
        apsb.replaceSubrange(704..<710, with: "System".utf8)
        put16(&apsb, 1, at: 964)
        objects[30] = DiskFixture.seal(apsb)
        var volOmap = Data(count: block)
        header(&volOmap, oid: 31, xid: xid, type: 0x4000000b); volOmap.put64(32, at: 48)
        volOmap.put64(snapshots.map(\.1).max() ?? 0, at: 64)
        objects[31] = DiskFixture.seal(volOmap)
        // The live tree's root (newest), its older version the snapshot sees, and its children.
        var mappings = [omapEntry(oid: 1028, xid: snapXID, paddr: 49), omapEntry(oid: 1028, xid: xid, paddr: 50),
                        omapEntry(oid: 1029, xid: xid, paddr: 51)]
        if !unresolvable { mappings.append(omapEntry(oid: 1030, xid: xid, paddr: 52)) }
        objects[32] = node(oid: 32, entries: mappings, leaf: true, root: true, fixed: (16, 16))
        objects[40] = node(oid: 40, entries: [], leaf: true, root: true)
        // The snapshots' metadata; only the youngest has extents here.
        let youngest = snapshots.map(\.1).max() ?? 0
        objects[41] = node(oid: 41, entries: snapshots.map { name, snapXID in
            var val = Data(count: 50 + name.utf8.count + 1)
            val.put64(snapXID == youngest ? 60 : 61, at: 0); val.put64(70, at: 8)
            val.put32(0x40000002, at: 40)
            put16(&val, UInt16(name.utf8.count + 1), at: 48)
            val.replaceSubrange(50..<(50 + name.utf8.count), with: name.utf8)
            return (le(1 << 60 | snapXID), val)
        }, leaf: true, root: true)
        objects[60] = node(oid: 60, entries: [physExtent(1000, 100, kind: 1), physExtent(2000, 50, kind: 1), physExtent(3000, 10, kind: 2)],
                           leaf: true, root: true)
        objects[61] = node(oid: 61, entries: [physExtent(500, 20, kind: 1)], leaf: true, root: true)
        // The live file system: an index root over two leaves.
        let first = [(key: le(3 << 60 | 16), val: Data(count: 92)),
                     fileExtent(object: 16, logical: 0, start: 1000, blocks: 40),
                     fileExtent(object: 16, logical: 1 << 20, start: 0, blocks: 8)]
        let second = [fileExtent(object: 17, logical: 0, start: 2040, blocks: 5),
                      fileExtent(object: 18, logical: 0, start: 5000, blocks: 10)]
        objects[50] = node(oid: 1028, entries: [(first[0].key, le(1029)), (second[0].key, le(1030))], leaf: false, root: true)
        objects[51] = node(oid: 1029, entries: first, leaf: true, root: false)
        objects[52] = node(oid: 1030, entries: second, leaf: true, root: false)

        let bytes = Int64(blocks) * Int64(block)
        let size = block
        let read: GPTImage.Reader = { offset, count in
            var data = Data()
            var at = offset
            while data.count < count {
                let index = UInt64(at / Int64(size)), within = Int(at % Int64(size))
                let object = objects[index] ?? Data(count: size)
                let take = min(size - within, count - data.count)
                data.append(object[within..<(within + take)])
                at += Int64(take)
            }
            return data
        }
        return (bytes, read)
    }

    // MARK: Tests

    func testRangesOnlyTheSnapshotUses() {
        XCTAssertEqual(APFSSnapshotReport.exclusiveBlocks(snapshotExtents: [(1000, 100), (2000, 50)],
                                                         liveExtents: [(1000, 40), (2040, 5), (5000, 10)]), 105)
        // Overlapping and unsorted live extents count once.
        XCTAssertEqual(APFSSnapshotReport.exclusiveBlocks(snapshotExtents: [(0, 100)], liveExtents: [(50, 30), (10, 20), (60, 30)]), 40)
        XCTAssertEqual(APFSSnapshotReport.exclusiveBlocks(snapshotExtents: [(0, 100)], liveExtents: [(0, 100)]), 0)
        XCTAssertEqual(APFSSnapshotReport.exclusiveBlocks(snapshotExtents: [(0, 100)], liveExtents: []), 100)
    }

    func testCountsTheNewExtentsNoLiveFileReferences() throws {
        let (bytes, read) = container(snapshots: [("orig-fs", snapXID)])
        let report = try APFSSnapshotReport.capture(partitionBytes: bytes, read: read)
        let snapshot = try XCTUnwrap(report.volumes.first?.snapshots.first)
        XCTAssertNil(snapshot.parseNote)
        // 100 - 40 at 1000, 50 - 5 at 2000; the update at 3000 is an older slice's.
        XCTAssertEqual(snapshot.exclusiveBlocks, 105)
        let state = try XCTUnwrap(SystemSnapshots.state(mounted: ["orig-fs"], report: report, minimumBytes: 1_000_000_000,
                                                        allocatedBytes: 120_000 * 4096))
        XCTAssertEqual(state.exclusiveBytes, 105 * 4096)
        XCTAssertTrue(state.removable)
    }

    func testOnlyTheYoungestSnapshotIsCounted() throws {
        let (bytes, read) = container(snapshots: [("older", 3), ("orig-fs", snapXID)])
        let report = try APFSSnapshotReport.capture(partitionBytes: bytes, read: read)
        let snapshots = try XCTUnwrap(report.volumes.first?.snapshots)
        XCTAssertEqual(snapshots.first { $0.name == "orig-fs" }?.exclusiveBlocks, 105)
        let older = try XCTUnwrap(snapshots.first { $0.name == "older" })
        XCTAssertNil(older.exclusiveBlocks, "a younger snapshot may share its blocks")
    }

    func testNoCountWhereTheLiveTreeCanNotBeReadWhole() throws {
        let (bytes, read) = container(snapshots: [("orig-fs", snapXID)], unresolvable: true)
        let report = try APFSSnapshotReport.capture(partitionBytes: bytes, read: read)
        XCTAssertNil(report.volumes.first?.snapshots.first?.exclusiveBlocks, "a partial walk would overstate it")
        let state = try XCTUnwrap(SystemSnapshots.state(mounted: ["orig-fs"], report: report, minimumBytes: 1_000_000_000))
        XCTAssertNil(state.exclusiveBytes)
    }

    func testTheHeldEstimateLeavesOutTheSnapshotsOwnBlocks() {
        let snap = { (exclusive: UInt64?) in
            APFSSnapshotReport.SnapshotDetail(name: "orig-fs", xid: 7, extentrefTreeOID: 1, extentrefTreeType: 0, sblockOID: 2, flags: 0,
                                             isRootTo: false, isRevertTo: false, extentMinBlock: 1, extentMaxBlock: 7_000_000,
                                             treeNodeMaxBlock: nil, treeNodeCount: 1, effectiveTidemarkBlock: 7_000_000,
                                             effectiveTidemarkBytes: 7_000_000 * 4096, estimatedMinimumBytes: 0, parseNote: nil,
                                             exclusiveBlocks: exclusive)
        }
        let volume = { (s: APFSSnapshotReport.SnapshotDetail) in
            APFSSnapshotReport.VolumeDetail(index: 1, fsOID: 1, name: "System", uuid: UUID(), role: 1, roleName: "", allocatedBlocks: 1,
                                            numSnapshots: 1, rootToXID: 0, revertToXID: 0, omapMostRecentSnapXID: 0, liveExtentMinBlock: 1,
                                            liveExtentMaxBlock: 1_000_000, snapshotOmapMaxBlock: nil, liveOmapMaxBlock: 1_000_000,
                                            snapshots: [s], parseNote: nil)
        }
        let report = { (s: APFSSnapshotReport.SnapshotDetail) in
            APFSSnapshotReport(containerID: UUID(), transactionID: 1, blockSize: 4096, blockCount: 7_714_844, maxFileSystems: 100,
                               alignmentBlocks: 256, maxSnapshotTidemarkBlock: 0, maxSnapshotTidemarkBytes: 0, estimatedSnapshotMinimumBytes: nil,
                               pinningVolume: nil, pinningSnapshot: nil, volumes: [volume(s)])
        }
        let minimum: Int64 = 29_600_000_000, allocated: Int64 = 12_000_000_000
        let without = SystemSnapshots.heldBytes(by: snap(nil), in: volume(snap(nil)), report: report(snap(nil)),
                                                minimumBytes: minimum, allocatedBytes: allocated)
        let with = SystemSnapshots.heldBytes(by: snap(500_000), in: volume(snap(500_000)), report: report(snap(500_000)),
                                             minimumBytes: minimum, allocatedBytes: allocated)
        XCTAssertGreaterThan(try XCTUnwrap(with), try XCTUnwrap(without), "its own 2 GB no longer count as what stays")
    }

    /// iPhone 6 Plus, iOS 12.5.8, checkra1n (orchard#450): the periodic check reads
    /// through the buffer cache, and one read gave the newest checkpoint with an
    /// object map node of an older transaction. "Volume … has no entry in the
    /// container object map" kept the update snapshot and the split offered 0 GB.
    /// Such a read now offers the snapshot; the consistent read before the removal
    /// decides, and refuses on the same failure.
    func testATornBufferedReadOffersTheSnapshotAndTheConsistentReadDecides() throws {
        let update = SystemSnapshot.updatePrefix + "0D05"
        let (bytes, torn) = container(snapshots: [(update, snapXID)], staleContainerMap: true)
        var note: String?
        XCTAssertThrowsError(try APFSSnapshotReport.capture(partitionBytes: bytes, read: torn)) { note = $0.localizedDescription }
        XCTAssertEqual(note, "Volume 1026 has no entry in the container object map.")

        let offered = try XCTUnwrap(SystemSnapshots.state(mounted: [update], root: "", boot: update, report: nil, reportNote: note,
                                                          tentative: true, minimumBytes: 63_459_819_520))
        XCTAssertTrue(offered.removable); XCTAssertNil(offered.reason); XCTAssertNil(offered.heldBytes)
        let refused = try XCTUnwrap(SystemSnapshots.state(mounted: [update], root: "", boot: update, report: nil, reportNote: note,
                                                          minimumBytes: 63_459_819_520))
        XCTAssertFalse(refused.removable)
        XCTAssertEqual(refused.reason, "Its metadata could not be read: Volume 1026 has no entry in the container object map..")

        // The consistent read: the first attempt is torn, the next one whole.
        let (_, whole) = container(snapshots: [(update, snapXID)])
        var attempt = 0
        let (report, attempts) = try APFSSnapshotReport.firstConsistent(attempts: 4, pause: 0, sleep: { _ in }) {
            attempt += 1
            return (xid, try APFSSnapshotReport.capture(partitionBytes: bytes, read: attempt == 1 ? torn : whole), xid)
        }
        XCTAssertEqual(attempts, 2)
        let state = try XCTUnwrap(SystemSnapshots.state(mounted: [update], root: "", boot: update, report: report,
                                                        minimumBytes: 1_000_000_000, allocatedBytes: 120_000 * 4096))
        XCTAssertTrue(state.removable); XCTAssertEqual(state.exclusiveBytes, 105 * 4096)
    }

    func testWaitingForARemovalIsBounded() {
        var asked = 0, slept: [TimeInterval] = []
        XCTAssertTrue(SystemSnapshots.waitUntilGone(attempts: 5, pause: 2, sleep: { slept.append($0) }) { asked += 1; return asked < 3 })
        XCTAssertEqual(asked, 3); XCTAssertEqual(slept, [2, 2])
        asked = 0; slept = []
        XCTAssertFalse(SystemSnapshots.waitUntilGone(attempts: 4, pause: 1, sleep: { slept.append($0) }) { asked += 1; return true })
        XCTAssertEqual(asked, 4); XCTAssertEqual(slept.count, 3)
    }
}
