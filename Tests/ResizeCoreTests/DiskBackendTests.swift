import XCTest
import Foundation
@testable import ResizeCore
import ResizeDevice

struct DiskFixture {
    let url: URL
    let source: DeviceSource
    let containerBytes: Int64
    let partitionBytes: Int64
    /// Where the RecoveryOSContainer of the tvOS layout starts (nil otherwise).
    let recoveryFirstLBA: Int64?
    static let recoveryID = UUID(uuidString: "00000000-0000-0000-0000-000000000003")!
    static let recoverySentinel = Data("Apple's recovery system".utf8)
    init(directory: URL, sector: Int64 = 4096) throws {
        try self.init(directory: directory, sector: sector, tvOS: false)
    }
    /// `tvOS`: the stock disk of an Apple TV HD on tvOS 14 and later (orchard#820):
    /// 32 GB of 4096-byte sectors, the system's APFS partition "Container"
    /// (LBA 6-7,741,849, disk0s1) and a second APFS partition
    /// "RecoveryOSContainer" (LBA 7,741,850-7,812,494, 70,645 sectors) ending at
    /// the last usable sector. A sparse file; only metadata is written.
    init(directory: URL, sector: Int64 = 4096, tvOS: Bool) throws {
        url = directory.appendingPathComponent("disk.img")
        source = DeviceSource(path: url.path, fixtureSectorSize: sector, writesEnabled: true,
                              fixtureSystemDevice: tvOS ? "com.apple.os.update-3AED434B@/dev/disk0s1s1" : nil)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        let totalBytes: Int64 = tvOS ? 7_812_500 * sector : 64 * 1024 * 1024
        try file.truncate(atOffset: UInt64(totalBytes))
        let total = totalBytes / sector, tableBytes = Int(alignUp(128 * 128, to: sector)), tableBlocks = Int64(tableBytes) / sector
        let firstUsable = 2 + tableBlocks, lastUsable = total - tableBlocks - 2
        let start: Int64 = tvOS ? firstUsable : 256
        containerBytes = tvOS ? 24_000_000_000 : 32 * 1024 * 1024
        partitionBytes = tvOS ? (7_741_849 - start + 1) * sector : 48 * 1024 * 1024
        recoveryFirstLBA = tvOS ? start + partitionBytes / sector : nil
        var mbr = Data(count: Int(sector))
        mbr[450] = 0xee; mbr.put32(1, at: 454); mbr.put32(UInt32(total - 1), at: 458)
        mbr[510] = 0x55; mbr[511] = 0xaa
        var table = Data(count: tableBytes)
        func entry(_ index: Int, type: String, id: UUID, first: Int64, last: Int64, name: String) {
            let at = index * 128
            table.putGPTUUID(UUID(uuidString: type)!, at: at)
            table.putGPTUUID(id, at: at + 16)
            table.put64(UInt64(first), at: at + 32); table.put64(UInt64(last), at: at + 40)
            for (offset, word) in name.utf16.enumerated() {
                table[at + 56 + offset * 2] = UInt8(truncatingIfNeeded: word)
                table[at + 57 + offset * 2] = UInt8(truncatingIfNeeded: word >> 8)
            }
        }
        let apfsID = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        if tvOS {
            entry(0, type: apfsTypeGUID, id: apfsID, first: start, last: start + partitionBytes / sector - 1, name: "Container")
            entry(1, type: apfsTypeGUID, id: Self.recoveryID, first: recoveryFirstLBA!, last: lastUsable, name: "RecoveryOSContainer")
        } else {
            entry(0, type: "C12A7328-F81F-11D2-BA4B-00A0C93EC93B", id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
                  first: firstUsable, last: start - 1, name: "")
            table.put64(0x1000000000000000, at: 48)
            entry(1, type: apfsTypeGUID, id: apfsID, first: start, last: start + partitionBytes / sector - 1, name: "APFS test")
        }
        func header(current: Int64, backup: Int64, at: Int64) -> Data {
            var h = Data(count: Int(sector))
            h.replaceSubrange(0..<8, with: "EFI PART".utf8)
            h.put32(0x00010000, at: 8); h.put32(92, at: 12)
            h.put64(UInt64(current), at: 24); h.put64(UInt64(backup), at: 32)
            h.put64(UInt64(firstUsable), at: 40); h.put64(UInt64(lastUsable), at: 48)
            h.putGPTUUID(UUID(uuidString: "00000000-0000-0000-0000-000000000099")!, at: 56)
            h.put64(UInt64(at), at: 72); h.put32(128, at: 80); h.put32(128, at: 84)
            h.put32(DiskChecksums.crc32(Data(table.prefix(128 * 128))), at: 88)
            h.put32(DiskChecksums.crc32(Data(h.prefix(92))), at: 16)
            return h
        }
        func write(_ data: Data, at: Int64) throws { try file.seek(toOffset: UInt64(at)); try file.write(contentsOf: data) }
        try write(mbr, at: 0)
        try write(header(current: 1, backup: total - 1, at: 2), at: sector)
        try write(table, at: sector * 2)
        try write(table, at: sector * (total - tableBlocks - 1))
        try write(header(current: total - 1, backup: 1, at: total - tableBlocks - 1), at: sector * (total - 1))

        let block: Int64 = 4096, blocks = containerBytes / block, xid: UInt64 = 42, smOID: UInt64 = 0x1000
        let volumeID = UUID(uuidString: "00000000-0000-0000-0000-000000000088")!.uuid
        var nxb = Data(count: Int(block))
        nxb.put64(1, at: 8); nxb.put64(xid, at: 16); nxb.put32(0x80000001, at: 24)
        nxb.replaceSubrange(32..<36, with: "NXSB".utf8); nxb.put32(UInt32(block), at: 36); nxb.put64(UInt64(blocks), at: 40)
        nxb.replaceSubrange(72..<88, with: [volumeID.0,volumeID.1,volumeID.2,volumeID.3,volumeID.4,volumeID.5,volumeID.6,volumeID.7,volumeID.8,volumeID.9,volumeID.10,volumeID.11,volumeID.12,volumeID.13,volumeID.14,volumeID.15])
        nxb.put32(8, at: 104); nxb.put64(1, at: 112); nxb.put64(smOID, at: 152)
        var map = Data(count: Int(block))
        map.put64(2, at: 8); map.put64(xid, at: 16); map.put32(0x8000000c, at: 24)
        map.put32(1, at: 32); map.put32(1, at: 36)
        map.put32(0x80000005, at: 40); map.put32(UInt32(block), at: 48)
        map.put64(smOID, at: 64); map.put64(10, at: 72)
        var sm = Data(count: Int(block))
        sm.put64(smOID, at: 8); sm.put64(xid, at: 16); sm.put32(0x80000005, at: 24)
        sm.put32(UInt32(block), at: 32); sm.put64(UInt64(blocks), at: 48); sm.put64(UInt64(blocks - 2048), at: 72)
        try write(Self.seal(nxb), at: start * sector)
        try write(Self.seal(map), at: start * sector + block)
        try write(Self.seal(nxb), at: start * sector + 2 * block)
        try write(Self.seal(sm), at: start * sector + 10 * block)
        try write(Data("Do not alter APFS user data".utf8), at: start * sector + 1_048_576)
        if let recovery = recoveryFirstLBA {
            // Recognisably another container (other UUID), with data that must stay.
            var other = nxb
            other.replaceSubrange(72..<88, with: [UInt8](repeating: 0x77, count: 16))
            other.put64(70_645, at: 40)
            try write(Self.seal(other), at: recovery * sector)
            try write(Self.recoverySentinel, at: recovery * sector + 1_048_576)
        }
        try file.synchronize()
    }
    static func seal(_ data: Data) -> Data {
        var data = data
        let modulus: UInt64 = 0xffffffff
        var a: UInt64 = 0, b: UInt64 = 0
        for at in stride(from: 8, to: data.count, by: 4) {
            a = (a + UInt64(data.le32(at))) % modulus; b = (b + a) % modulus
        }
        let low = (modulus - (a + b) % modulus) % modulus
        let high = (modulus - (a + low) % modulus) % modulus
        data.put64(high << 32 | low, at: 0)
        return data
    }
}

final class DiskBackendTests: XCTestCase {
    func withFixture(_ sector: Int64 = 4096, run: (DiskFixture) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try run(DiskFixture(directory: directory, sector: sector))
    }
    func testKnownCRCVector() { XCTAssertEqual(DiskChecksums.crc32(Data("123456789".utf8)), 0xcbf43926) }
    func testInspectAPFSAndBothGPTCopies() throws {
        for sector: Int64 in [512, 4096] {
            try withFixture(sector) { fixture in
                let inspected = try DeviceInspector.inspect(fixture.source)
                XCTAssertEqual(inspected.layout.containerBytes, fixture.containerBytes)
                XCTAssertEqual(inspected.layout.backingBytes, fixture.partitionBytes)
                XCTAssertEqual(inspected.layout.allocatedBytes, 8 * 1024 * 1024)
                XCTAssertEqual(inspected.layout.apfs.bsdName, "disk0s2")
                XCTAssertEqual(inspected.transactionID, 42)
                XCTAssertNil(inspected.layout.minimumContainerBytes) // Never invent a minimum.
            }
        }
    }
    func testRealGPTWriterAgainstRegularFilesOnly() throws {
        for sector: Int64 in [512, 4096] {
            try withFixture(sector) { fixture in
                let before = try DeviceInspector.inspect(fixture.source)
                let disk = try RawDisk(fixture.source)
                let sentinelOffset = before.layout.apfs.firstLBA * sector + 1_048_576
                let sentinel = try disk.read(sentinelOffset, 32)
                let plan = try Planner.make(PlanRequest(revision: before.layout.revision, requestedBytes: fixture.containerBytes, createLinux: true), on: before.layout)
                let shrink = DeviceJob(source: fixture.source, step: .shrinkPartition, plan: plan,
                                       expectedGPT: before.gpt, expectedContainerBytes: fixture.containerBytes)
                XCTAssertEqual(DeviceWorker.execute(shrink).outcome, .success)
                let middle = try DeviceInspector.inspect(fixture.source)
                XCTAssertEqual(middle.layout.backingBytes, fixture.containerBytes)
                let create = DeviceJob(source: fixture.source, step: .createLinux, plan: plan,
                                       expectedGPT: middle.gpt, expectedContainerBytes: fixture.containerBytes)
                XCTAssertEqual(DeviceWorker.execute(create).outcome, .success)
                let after = try DeviceInspector.inspect(fixture.source)
                XCTAssertEqual(after.layout.partitions.count, 3)
                XCTAssertEqual(after.gpt.mbr, before.gpt.mbr)
                XCTAssertEqual(after.gpt.primaryTable.prefix(128), before.gpt.primaryTable.prefix(128))
                XCTAssertEqual(try disk.read(sentinelOffset, 32), sentinel)
                XCTAssertEqual(after.layout.apfs.id, before.layout.apfs.id)
                XCTAssertEqual(after.layout.containerID, before.layout.containerID)
            }
        }
    }
    func testExpansionRemovesTheApprovedPartitionsInOneVerifiedWrite() throws {
        for sector: Int64 in [512, 4096] {
            try withFixture(sector) { fixture in
                // A Linux partition after a shrunk APFS partition, as after an earlier install.
                let start = try DeviceInspector.inspect(fixture.source)
                let setup = try Planner.make(PlanRequest(revision: start.layout.revision, requestedBytes: fixture.containerBytes, createLinux: true), on: start.layout)
                for step in [OperationStep.shrinkPartition, .createLinux] {
                    let now = try DeviceInspector.inspect(fixture.source)
                    XCTAssertEqual(DeviceWorker.execute(DeviceJob(source: fixture.source, step: step, plan: setup,
                                                                  expectedGPT: now.gpt, expectedContainerBytes: fixture.containerBytes)).outcome, .success)
                }
                let before = try DeviceInspector.inspect(fixture.source)
                let linux = try XCTUnwrap(before.layout.partitions.first { $0.kind == .linux })
                let disk = try RawDisk(fixture.source)
                let sentinelOffset = before.layout.apfs.firstLBA * sector + 1_048_576
                let sentinel = try disk.read(sentinelOffset, 32)
                var layout = before.layout
                layout.growthSupported = true
                let plan = try Planner.make(PlanRequest(revision: layout.revision, requestedBytes: fixture.partitionBytes,
                                                        createLinux: false, replacing: [linux.id]), on: layout)
                // Refused while the partitions after APFS aren't exactly the approved ones.
                var wrong = plan
                wrong.request.replacing = [UUID()]
                XCTAssertEqual(DeviceWorker.execute(DeviceJob(source: fixture.source, step: .expandPartition, plan: wrong,
                                                              expectedGPT: before.gpt, expectedContainerBytes: fixture.containerBytes)).outcome, .refused)
                let result = DeviceWorker.execute(DeviceJob(source: fixture.source, step: .expandPartition, plan: plan,
                                                            expectedGPT: before.gpt, expectedContainerBytes: fixture.containerBytes))
                XCTAssertEqual(result.outcome, .success, result.message)
                let after = try DeviceInspector.inspect(fixture.source)
                XCTAssertEqual(after.layout.partitions.count, 2)
                XCTAssertFalse(after.layout.partitions.contains { $0.id == linux.id })
                XCTAssertEqual(after.layout.backingBytes, fixture.partitionBytes)
                XCTAssertEqual(after.gpt, try before.gpt.changingEnd(partitionID: before.layout.backingPartitionID,
                                                                     to: plan.after.apfs.lastLBA, removing: [linux.id]))
                XCTAssertEqual(try disk.read(sentinelOffset, 32), sentinel)
                XCTAssertEqual(after.layout.containerID, before.layout.containerID)
            }
        }
    }
    /// The review's pre-check accepts growing over the partitions approved for
    /// erasing, and erasing them to create a new Linux partition.
    func testPreflightAcceptsErasingFollowingPartitions() throws {
        for sector: Int64 in [512, 4096] {
            try withFixture(sector) { fixture in
                let start = try DeviceInspector.inspect(fixture.source)
                let setup = try Planner.make(PlanRequest(revision: start.layout.revision, requestedBytes: fixture.containerBytes, createLinux: true), on: start.layout)
                for step in [OperationStep.shrinkPartition, .createLinux] {
                    let now = try DeviceInspector.inspect(fixture.source)
                    XCTAssertEqual(DeviceWorker.execute(DeviceJob(source: fixture.source, step: step, plan: setup,
                                                                  expectedGPT: now.gpt, expectedContainerBytes: fixture.containerBytes)).outcome, .success)
                }
                let before = try DeviceInspector.inspect(fixture.source)
                let linux = try XCTUnwrap(before.layout.partitions.first { $0.kind == .linux })
                var layout = before.layout
                layout.growthSupported = true
                let grow = try Planner.make(PlanRequest(revision: layout.revision, requestedBytes: fixture.partitionBytes,
                                                        createLinux: false, replacing: [linux.id]), on: layout)
                XCTAssertNoThrow(try DeviceEngine.preflight(grow, gpt: before.gpt, layout: layout))
                let fresh = try Planner.make(PlanRequest(revision: layout.revision, requestedBytes: layout.containerBytes,
                                                         createLinux: true, replacing: [linux.id]), on: layout)
                XCTAssertNoThrow(try DeviceEngine.preflight(fresh, gpt: before.gpt, layout: layout))
                // Growing over a partition that is not approved stays refused.
                var unapproved = grow
                unapproved.request.replacing = []
                XCTAssertThrowsError(try DeviceEngine.preflight(unapproved, gpt: before.gpt, layout: layout))
            }
        }
    }

    func testErasingFollowingPartitionsThenCreatingLinux() throws {
        for sector: Int64 in [512, 4096] {
            try withFixture(sector) { fixture in
                let start = try DeviceInspector.inspect(fixture.source)
                let setup = try Planner.make(PlanRequest(revision: start.layout.revision, requestedBytes: fixture.containerBytes, createLinux: true), on: start.layout)
                for step in [OperationStep.shrinkPartition, .createLinux] {
                    let now = try DeviceInspector.inspect(fixture.source)
                    XCTAssertEqual(DeviceWorker.execute(DeviceJob(source: fixture.source, step: step, plan: setup,
                                                                  expectedGPT: now.gpt, expectedContainerBytes: fixture.containerBytes)).outcome, .success)
                }
                let before = try DeviceInspector.inspect(fixture.source)
                let old = try XCTUnwrap(before.layout.partitions.first { $0.kind == .linux })
                let plan = try Planner.make(PlanRequest(revision: before.layout.revision, requestedBytes: before.layout.containerBytes,
                                                        createLinux: true, replacing: [old.id]), on: before.layout)
                for step in plan.steps where [.shrinkPartition, .createLinux].contains(step) {
                    let now = try DeviceInspector.inspect(fixture.source)
                    let result = DeviceWorker.execute(DeviceJob(source: fixture.source, step: step, plan: plan,
                                                                expectedGPT: now.gpt, expectedContainerBytes: fixture.containerBytes))
                    XCTAssertEqual(result.outcome, .success, result.message)
                }
                let after = try DeviceInspector.inspect(fixture.source)
                let fresh = try XCTUnwrap(after.layout.partitions.first { $0.kind == .linux })
                XCTAssertEqual(after.layout.partitions.count, before.layout.partitions.count)
                XCTAssertNotEqual(fresh.id, old.id)
                XCTAssertEqual(fresh.bsdName, old.bsdName)
                XCTAssertEqual(after.layout.containerID, before.layout.containerID)
            }
        }
    }
    func testStaleOrUnsafeWritesRefusedBeforeMutation() throws {
        try withFixture { fixture in
            let before = try DeviceInspector.inspect(fixture.source)
            let plan = try Planner.make(PlanRequest(revision: before.layout.revision, requestedBytes: fixture.containerBytes, createLinux: false), on: before.layout)
            var job = DeviceJob(source: fixture.source, step: .shrinkPartition, plan: plan,
                                expectedGPT: before.gpt, expectedContainerBytes: fixture.containerBytes)
            job.expectedGPT.primaryHeader[24] ^= 1
            XCTAssertEqual(DeviceWorker.execute(job).outcome, .refused)
            XCTAssertEqual(try RawDisk(fixture.source).gpt(), before.gpt)
            job.expectedGPT = before.gpt
            job.source.writesEnabled = false
            XCTAssertEqual(DeviceWorker.execute(job).outcome, .refused)
        }
    }
    func testCorruptGPTAndAPFSNeverAccepted() throws {
        try withFixture { fixture in
            let disk = try RawDisk(fixture.source)
            let gpt = try disk.gpt()
            let file = try FileHandle(forWritingTo: fixture.url)
            defer { try? file.close() }
            try file.seek(toOffset: UInt64(fixture.source.fixtureSectorSize! + 16))
            try file.write(contentsOf: Data([0,0,0,0]))
            XCTAssertThrowsError(try disk.gpt())
            try file.seek(toOffset: UInt64(fixture.source.fixtureSectorSize!))
            try file.write(contentsOf: gpt.primaryHeader)
            let part = try gpt.partitions(diskName: "disk0").first { $0.kind == .apfs }!
            try file.seek(toOffset: UInt64(part.firstLBA * fixture.source.fixtureSectorSize!))
            try file.write(contentsOf: Data(repeating: 0, count: 4096 * 9))
            XCTAssertThrowsError(try DeviceInspector.inspect(fixture.source))
        }
    }
    // MARK: Apple TV HD, tvOS 14 and later: a second APFS partition at the end (orchard#820)

    func withTVOSFixture(run: (DiskFixture) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try run(DiskFixture(directory: directory, tvOS: true))
    }
    func testMainAPFSIsTheOneHoldingTheRunningSystem() throws {
        try withTVOSFixture { fixture in
            let parts = try RawDisk(fixture.source).gpt().partitions(diskName: "disk0")
            XCTAssertEqual(parts.filter { $0.kind == .apfs }.count, 2)
            for devices in [["/dev/disk0s1s1"], ["com.apple.os.update-ABC@/dev/disk0s1s1", "/dev/disk0s1s2"], ["/dev/md0", "/dev/disk0s1s2"]] {
                XCTAssertEqual(try Partition.mainAPFS(in: parts, systemDevices: devices).name, "Container")
            }
            // By the mount, never by size or name.
            XCTAssertEqual(try Partition.mainAPFS(in: parts, systemDevices: ["/dev/disk0s2s1"]).name, "RecoveryOSContainer")
            for devices in [[], ["/dev/md0"], ["/dev/disk0s11s1"], ["/dev/disk0s1"], ["/dev/disk0s1s1", "/dev/disk0s2s1"]] {
                XCTAssertThrowsError(try Partition.mainAPFS(in: parts, systemDevices: devices), "\(devices)")
            }
            // One APFS partition needs no mount to tell.
            let single = parts.filter { $0.name == "Container" }
            XCTAssertEqual(try Partition.mainAPFS(in: single, systemDevices: []).name, "Container")
        }
    }
    /// tvOS 26 mounts the system from a disk of the container's own
    /// ("/dev/disk1s1"), naming no partition of disk0 (orchard#892).
    func testMainAPFSByTheContainersUUID() throws {
        try withTVOSFixture { fixture in
            let parts = try RawDisk(fixture.source).gpt().partitions(diskName: "disk0")
            let system = UUID(), recovery = UUID()
            let ids = { (part: Partition) -> UUID? in part.name == "Container" ? system : recovery }
            let devices = ["com.apple.os.update-ABC@/dev/disk1s1", "/dev/disk1s2"]
            XCTAssertEqual(try Partition.mainAPFS(in: parts, systemDevices: devices, systemContainerIDs: [system], containerID: ids).name, "Container")
            XCTAssertEqual(try Partition.mainAPFS(in: parts, systemDevices: devices, systemContainerIDs: [recovery], containerID: ids).name, "RecoveryOSContainer")
            // A mount naming a partition of disk0 decides first.
            XCTAssertEqual(try Partition.mainAPFS(in: parts, systemDevices: ["/dev/disk0s1s1"], systemContainerIDs: [recovery], containerID: ids).name, "Container")
            for wanted in [[], [UUID()], [system, recovery]] {
                XCTAssertThrowsError(try Partition.mainAPFS(in: parts, systemDevices: devices, systemContainerIDs: wanted, containerID: ids), "\(wanted)")
            }
            XCTAssertThrowsError(try Partition.mainAPFS(in: parts, systemDevices: devices)) { error in
                XCTAssertTrue("\(error)".contains("/dev/disk1s2"), "\(error)")
            }
            // The fixture's own superblock, read through the inspection.
            let part = try XCTUnwrap(parts.first { $0.name == "Container" })
            let file = try FileHandle(forReadingFrom: fixture.url)
            defer { try? file.close() }
            try file.seek(toOffset: UInt64(part.firstLBA * fixture.source.fixtureSectorSize!))
            let id = try XCTUnwrap(Partition.containerUUID(superblock: try XCTUnwrap(file.read(upToCount: 4096))))
            var source = fixture.source
            source.fixtureSystemDevice = "/dev/disk1s1"
            source.fixtureSystemContainerID = id
            XCTAssertEqual(try DeviceInspector.inspect(source).layout.apfs.name, "Container")
            source.fixtureSystemContainerID = UUID()
            XCTAssertThrowsError(try DeviceInspector.inspect(source))
        }
    }
    func testContainerDeviceOfAMount() {
        XCTAssertEqual(Partition.containerDevice(of: "/dev/disk0s1s1"), "disk0s1")
        XCTAssertEqual(Partition.containerDevice(of: "com.apple.os.update-ABC@/dev/disk1s1"), "disk1")
        XCTAssertEqual(Partition.containerDevice(of: "/dev/disk12s10"), "disk12")
        for device in ["/dev/md0", "/dev/disk1", "disk1s1", "/dev/disks1", "/dev/disk1s", "devfs"] {
            XCTAssertNil(Partition.containerDevice(of: device), device)
        }
    }
    func testContainerUUIDOfASuperblock() {
        var block = Data(count: 4096)
        XCTAssertNil(Partition.containerUUID(superblock: block))
        block.replaceSubrange(32..<36, with: Data("NXSB".utf8))
        XCTAssertNil(Partition.containerUUID(superblock: block), "a zero UUID is none")
        let id = UUID()
        withUnsafeBytes(of: id.uuid) { block.replaceSubrange(72..<88, with: $0) }
        XCTAssertEqual(Partition.containerUUID(superblock: block), id)
        XCTAssertNil(Partition.containerUUID(superblock: block.prefix(80)))
    }
    func testTVOSRecoveryContainerIsLeftAlone() throws {
        try withTVOSFixture { fixture in
            var unknown = fixture.source
            unknown.fixtureSystemDevice = nil
            XCTAssertThrowsError(try DeviceInspector.inspect(unknown))
            let before = try DeviceInspector.inspect(fixture.source)
            let layout = before.layout
            XCTAssertEqual(layout.apfs.name, "Container")
            XCTAssertEqual(layout.apfs.bsdName, "disk0s1")
            XCTAssertEqual(layout.apfs.firstLBA, 6)
            XCTAssertEqual(layout.apfs.lastLBA, 7_741_849)
            XCTAssertEqual(layout.lastUsableLBA, 7_812_494)
            let recovery = try XCTUnwrap(layout.partitions.first { $0.id == DiskFixture.recoveryID })
            XCTAssertEqual(recovery.firstLBA, 7_741_850)
            XCTAssertEqual(recovery.blocks, 70_645)
            XCTAssertEqual(layout.containerBytes, fixture.containerBytes)
            XCTAssertEqual(layout.followingBoundary, 7_741_849)
            XCTAssertTrue(layout.replaceableFollowing.isEmpty)
            // The recovery container is never approved for erasing.
            XCTAssertThrowsError(try Planner.make(PlanRequest(revision: layout.revision, requestedBytes: fixture.containerBytes,
                                                              createLinux: true, replacing: [recovery.id]), on: layout))

            // The split: APFS shrinks, a Linux partition fills the space up to the recovery container.
            let plan = try Planner.make(PlanRequest(revision: layout.revision, requestedBytes: fixture.containerBytes, createLinux: true), on: layout)
            try DeviceEngine.preflight(plan, gpt: before.gpt, layout: layout)
            for step in plan.steps where [.shrinkPartition, .createLinux].contains(step) {
                let now = try DeviceInspector.inspect(fixture.source)
                let result = DeviceWorker.execute(DeviceJob(source: fixture.source, step: step, plan: plan,
                                                            expectedGPT: now.gpt, expectedContainerBytes: fixture.containerBytes))
                XCTAssertEqual(result.outcome, .success, result.message)
            }
            let split = try DeviceInspector.inspect(fixture.source)
            let linux = try XCTUnwrap(split.layout.partitions.first { $0.kind == .linux })
            XCTAssertEqual(linux.lastLBA, 7_741_849)
            XCTAssertEqual(linux.firstLBA, alignUp(split.layout.apfs.lastLBA + 1, to: 8))
            XCTAssertEqual(split.layout.partitions.count, 3)
            XCTAssertEqual(split.gpt.primaryTable[128..<256], before.gpt.primaryTable[128..<256])
            XCTAssertEqual(split.layout.replaceableFollowing.map(\.id), [linux.id])

            // Erasing again: only the Linux partition; listing the recovery container is refused.
            let redo = try Planner.make(PlanRequest(revision: split.layout.revision, requestedBytes: fixture.containerBytes,
                                                    createLinux: true, replacing: [linux.id]), on: split.layout)
            XCTAssertThrowsError(try Planner.make(PlanRequest(revision: split.layout.revision, requestedBytes: fixture.containerBytes,
                                                              createLinux: true, replacing: [linux.id, recovery.id]), on: split.layout))
            var tampered = redo
            tampered.request.replacing = [linux.id, recovery.id]
            let step = try XCTUnwrap(redo.removalStep)
            XCTAssertEqual(DeviceWorker.execute(DeviceJob(source: fixture.source, step: step, plan: tampered,
                                                          expectedGPT: split.gpt, expectedContainerBytes: fixture.containerBytes)).outcome, .refused)
            for step in redo.steps where [.shrinkPartition, .createLinux].contains(step) {
                let now = try DeviceInspector.inspect(fixture.source)
                let result = DeviceWorker.execute(DeviceJob(source: fixture.source, step: step, plan: redo,
                                                            expectedGPT: now.gpt, expectedContainerBytes: fixture.containerBytes))
                XCTAssertEqual(result.outcome, .success, result.message)
            }
            let after = try DeviceInspector.inspect(fixture.source)
            XCTAssertEqual(after.layout.partitions.count, 3)
            XCTAssertFalse(after.layout.partitions.contains { $0.id == linux.id })
            XCTAssertEqual(after.gpt.primaryTable[128..<256], before.gpt.primaryTable[128..<256])
            XCTAssertEqual(try RawDisk(fixture.source).read(7_741_850 * 4096 + 1_048_576, DiskFixture.recoverySentinel.count),
                           DiskFixture.recoverySentinel)
        }
    }
    func testHostNeverOpensPhysicalDiskBackend() {
        XCTAssertThrowsError(try RawDisk(DeviceSource(path: "/dev/disk0", writesEnabled: true)))
    }
    func testGPTBoundsAndAttributePreservation() throws {
        try withFixture { fixture in
            let inspection = try DeviceInspector.inspect(fixture.source)
            let original = inspection.gpt
            XCTAssertThrowsError(try original.changingEnd(partitionID: inspection.layout.apfs.id, to: original.header.lastUsable + 1))
            let updated = try original.changingEnd(partitionID: inspection.layout.apfs.id, to: inspection.layout.apfs.lastLBA - 8)
            XCTAssertEqual(updated.primaryTable[176..<256], original.primaryTable[176..<256])
            XCTAssertEqual(updated.primaryTable.le64(48), 0x1000000000000000)
        }
    }
}
