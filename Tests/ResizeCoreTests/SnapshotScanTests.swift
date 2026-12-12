import XCTest
@testable import ResizeCore
@testable import ResizeDevice

/// orchard#618: after orig-fs was removed, a periodic inspection that landed during the
/// removal kept reporting it present with its old size, beside APFS's new minimum.
final class SnapshotScanTests: XCTestCase {
    private let present = SystemSnapshot(present: true, removable: true, heldBytes: 9_998_172_160)
    private let gone = SystemSnapshot(present: false, removable: false)

    func testAScanBegunBeforeARemovalNeverReplacesTheRemovalsRescan() {
        var scan = SnapshotScan()
        let periodic = Date(timeIntervalSince1970: 100), rescan = Date(timeIntervalSince1970: 105)
        XCTAssertTrue(scan.offer(system: gone, volumes: [], startedAt: rescan))
        // The periodic scan began before the removal and finishes after the rescan.
        XCTAssertFalse(scan.offer(system: present, volumes: nil, startedAt: periodic))
        XCTAssertEqual(scan.system, gone)
        XCTAssertEqual(scan.volumes, [])
        XCTAssertEqual(scan.startedAt, rescan)
        // A later scan replaces it, whatever it found.
        XCTAssertTrue(scan.offer(system: present, volumes: nil, startedAt: Date(timeIntervalSince1970: 170)))
        XCTAssertEqual(scan.system, present)
    }

    func testEveryKeptInspectionShowsTheNewestScan() {
        var scan = SnapshotScan()
        scan.offer(system: present, volumes: nil, startedAt: Date(timeIntervalSince1970: 40))
        // A periodic inspection taken during the removal, with the state from before it.
        var kept = StorageLayout.fixture()
        scan.apply(to: &kept)
        XCTAssertEqual(kept.systemSnapshot, present)
        // The removal's rescan lands after it; the inspection kept still shows the rescan.
        scan.offer(system: gone, volumes: [], startedAt: Date(timeIntervalSince1970: 105))
        scan.apply(to: &kept)
        XCTAssertEqual(kept.systemSnapshot, gone)
        XCTAssertEqual(kept.snapshotVolumes, [])
    }
}
