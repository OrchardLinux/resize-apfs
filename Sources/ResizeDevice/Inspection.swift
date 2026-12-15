import Foundation
import Darwin
import CommonCrypto
import ResizeCore
import NativeSystem

public struct DeviceSource: Codable, Equatable, Sendable {
    public var path: String
    public var fixtureSectorSize: Int64?
    public var writesEnabled: Bool
    /// A fixture's stand-in for the mounted system volume's device
    /// ("/dev/disk0s1s1"), for disks with more than one APFS partition.
    public var fixtureSystemDevice: String?
    /// A fixture's stand-in for the UUID of the container the system is
    /// mounted from, where its device names no partition of disk0.
    public var fixtureSystemContainerID: UUID?
    public init(path: String = "/dev/disk0", fixtureSectorSize: Int64? = nil, writesEnabled: Bool = false,
                fixtureSystemDevice: String? = nil, fixtureSystemContainerID: UUID? = nil) {
        self.path = path; self.fixtureSectorSize = fixtureSectorSize; self.writesEnabled = writesEnabled
        self.fixtureSystemDevice = fixtureSystemDevice; self.fixtureSystemContainerID = fixtureSystemContainerID
    }
    public var isFixture: Bool { fixtureSectorSize != nil }
    /// Where the running system's volumes are mounted from: statfs of / (the
    /// system volume or its snapshot) and of /private/var (the data volume).
    public var systemDevices: [String] {
        if isFixture { return fixtureSystemDevice.map { [$0] } ?? [] }
        return ["/", "/private/var"].compactMap { path in
            var info = statfs()
            guard statfs(path, &info) == 0 else { return nil }
            let name = info.f_mntfromname
            return withUnsafeBytes(of: name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        }
    }
}

extension DeviceSource {
    /// The UUIDs of the containers `devices` (the system's mounts) come from,
    /// read from each container device's superblock ("/dev/rdisk1" for
    /// "/dev/disk1s1"). A fixture names its container's UUID itself.
    func systemContainerIDs(_ devices: [String]) -> [UUID] {
        if isFixture { return fixtureSystemContainerID.map { [$0] } ?? [] }
        var ids: [UUID] = []
        for container in Set(devices.compactMap(Partition.containerDevice(of:))) {
            let fd = open("/dev/r" + container, O_RDONLY)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            var block = Data(count: 4096)
            let n = block.withUnsafeMutableBytes { pread(fd, $0.baseAddress!, 4096, 0) }
            if n == 4096, let id = Partition.containerUUID(superblock: block), !ids.contains(id) { ids.append(id) }
        }
        return ids
    }
}

public final class RawDisk {
    public let fd: Int32
    public let source: DeviceSource
    public let sectorSize: Int64
    public let totalBlocks: Int64
    /// `uncached`: read the disk's character device (/dev/rdisk0) where there is one.
    /// The block device goes through the kernel's buffer cache, which APFS's own
    /// writes don't go through: a block read earlier can come back as it was then.
    /// APFS metadata read while iOS runs needs what is on the disk now.
    public init(_ source: DeviceSource, uncached: Bool = false) throws {
        self.source = source
        var descriptor: Int32 = -1
        if uncached, !source.isFixture, source.path.hasPrefix("/dev/disk") {
            descriptor = raf_open_read("/dev/r" + source.path.dropFirst(5), 0)
        }
        if descriptor < 0 { descriptor = raf_open_read(source.path, source.isFixture ? 1 : 0) }
        guard descriptor >= 0 else { throw ResizeError("Cannot open the selected disk read-only: \(String(cString: strerror(errno))).") }
        do {
            if let sector = source.fixtureSectorSize {
                var st = stat()
                guard sector >= 512, sector <= 65536, sector.nonzeroBitCount == 1,
                      fstat(descriptor, &st) == 0, st.st_size > 0, st.st_size % sector == 0 else {
                    throw ResizeError("Invalid regular-file disk fixture.")
                }
                sectorSize = sector; totalBlocks = st.st_size / sector
            } else {
                var size: UInt32 = 0, count: UInt64 = 0
                guard raf_geometry(descriptor, &size, &count) == 0, size >= 512,
                      count > 64, count <= UInt64(Int64.max) / UInt64(size) else {
                    throw ResizeError("The disk geometry could not be established.")
                }
                sectorSize = Int64(size); totalBlocks = Int64(count)
            }
        } catch { close(descriptor); throw error }
        fd = descriptor
    }
    deinit { close(fd) }

    public func read(_ offset: Int64, _ length: Int) throws -> Data {
        guard offset >= 0, length > 0, length <= 64 * 1024 * 1024,
              offset <= sectorSize * totalBlocks - Int64(length) else { throw ResizeError("Metadata read is outside the disk bounds.") }
        var data = Data(count: length)
        try data.withUnsafeMutableBytes { buffer in
            var done = 0
            while done < length {
                let n = pread(fd, buffer.baseAddress!.advanced(by: done), length - done, off_t(offset + Int64(done)))
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw ResizeError("A metadata read failed or was incomplete.") }
                done += n
            }
        }
        return data
    }
    public func gpt() throws -> GPTImage {
        try GPTImage.capture(sectorSize: sectorSize, totalBlocks: totalBlocks, read: read)
    }
}

public struct DeviceInspection: Codable, Sendable {
    public var layout: StorageLayout
    public var gpt: GPTImage
    public var observedAt: Date
    public var transactionID: UInt64
}

public enum DeviceInspector {
    /// Blocking: the engine calls it without holding its lock, on the thread of
    /// the request, refresh loop or operation that needs it.
    /// APFS's minimum-size query can be slow and is asked of the live system
    /// volume, so it never runs twice at once and a recent answer is reused.
    /// Only for display and review: the resize steps pass `minimumMaxAge: 0`, and
    /// the worker asks APFS itself right before shrinking.
    private static let minimumLock = NSLock()
    private static var cachedMinimum: (key: String, bytes: Int64, at: Date)?
    /// Drops the reused answer, after anything that can change it (a snapshot
    /// removed or taken, an operation).
    public static func forgetMinimum() {
        minimumLock.lock(); cachedMinimum = nil; minimumLock.unlock()
    }
    private static func apfsMinimum(_ bsdName: String, key: String, maxAge: TimeInterval) -> Int64? {
        minimumLock.lock(); defer { minimumLock.unlock() }
        if let cached = cachedMinimum, cached.key == key, Date().timeIntervalSince(cached.at) <= maxAge { return cached.bytes }
        var bytes: Int64 = 0
        guard raf_apfs_minimum(bsdName, &bytes) == 0 else { cachedMinimum = nil; return nil }
        cachedMinimum = (key, bytes, Date())
        return bytes
    }

    /// `minimumReadOnly`: ask APFS's minimum even for a read-only source, for the
    /// helper's --snapshots (the query changes nothing).
    public static func inspect(_ source: DeviceSource, queryMinimum: Bool = true, minimumMaxAge: TimeInterval = 60,
                               minimumReadOnly: Bool = false) throws -> DeviceInspection {
        let disk = try RawDisk(source)
        let gpt = try disk.gpt()
        let parts = try gpt.partitions(diskName: "disk0")
        // The container of the running system; any other APFS partition (tvOS's
        // RecoveryOSContainer) is never read, resized or removed.
        let devices = source.systemDevices
        let part = try Partition.mainAPFS(in: parts, systemDevices: devices,
                                          systemContainerIDs: source.systemContainerIDs(devices)) { part in
            try? Partition.containerUUID(superblock: disk.read(part.firstLBA * disk.sectorSize, 4096))
        }
        let partBytes = part.blocks * disk.sectorSize
        let metadata = try APFSMetadata.capture(partitionBytes: partBytes) { offset, length in
            guard offset >= 0, offset <= partBytes - Int64(length) else { throw ResizeError("APFS metadata exceeds its backing partition.") }
            return try disk.read(part.firstLBA * disk.sectorSize + offset, length)
        }
        var minimum: Int64?
        if queryMinimum && (source.writesEnabled || minimumReadOnly) && !source.isFixture {
            // Checked against the metadata read just now, whether reused or fresh.
            let key = "\(part.bsdName)|\(metadata.containerID)|\(metadata.capacityBytes)"
            if let bytes = apfsMinimum(part.bsdName, key: key, maxAge: minimumMaxAge),
               bytes >= metadata.allocatedBytes, bytes > 0, bytes <= metadata.capacityBytes,
               bytes % max(4096, disk.sectorSize) == 0 { minimum = bytes }
        }
        let identity = gpt.primaryHeader + gpt.primaryTable + Data("\(metadata.containerID):\(metadata.capacityBytes)".utf8)
        let digest = sha256(identity)
        var layout = StorageLayout(revision: digest.gptUUID(at: 0)!, diskID: gpt.header.diskID,
                                   diskName: "disk0", deviceName: source.isFixture ? "Regular-file fixture" : machineName(),
                                   sectorSize: disk.sectorSize, totalBlocks: disk.totalBlocks,
                                   firstUsableLBA: gpt.header.firstUsable, lastUsableLBA: gpt.header.lastUsable,
                                   partitions: parts, containerID: metadata.containerID, backingPartitionID: part.id,
                                   containerBytes: metadata.capacityBytes, allocatedBytes: metadata.allocatedBytes,
                                   minimumContainerBytes: minimum, growthSupported: source.writesEnabled && !source.isFixture, issue: nil)
        try layout.validate()
        if !source.writesEnabled { layout.issue = "Inspection only. This overlay was built without storage-write permission." }
        return DeviceInspection(layout: layout, gpt: gpt, observedAt: Date(), transactionID: metadata.transactionID)
    }

    /// The APFS space map for sizing shrink steps, or nil when it cannot be read
    /// or does not describe the container `inspection` saw. Never a reason to
    /// refuse: the caller then uses fixed-size steps.
    public static func spaceMap(_ source: DeviceSource, matching inspection: DeviceInspection) -> APFSSpaceMap? {
        guard let disk = try? RawDisk(source) else { return nil }
        let part = inspection.layout.apfs
        let partBytes = part.blocks * disk.sectorSize
        let map = try? APFSSpaceMap.capture(partitionBytes: partBytes) { offset, length in
            guard offset >= 0, offset <= partBytes - Int64(length) else { throw ResizeError("APFS metadata exceeds its backing partition.") }
            return try disk.read(part.firstLBA * disk.sectorSize + offset, length)
        }
        guard let map, map.containerBytes == inspection.layout.containerBytes else { return nil }
        return map
    }

    private static func sha256(_ data: Data) -> Data {
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        data.withUnsafeBytes { buffer in _ = CC_SHA256(buffer.baseAddress, CC_LONG(buffer.count), &digest) }
        return Data(digest)
    }

    private static func machineName() -> String {
        var length = 0
        guard sysctlbyname("hw.machine", nil, &length, nil, 0) == 0, length > 0, length < 256 else { return "Device" }
        var buffer = [CChar](repeating: 0, count: length)
        guard sysctlbyname("hw.machine", &buffer, &length, nil, 0) == 0 else { return "Device" }
        return String(cString: buffer)
    }
}

/// The helper's journal: operation.json, the original GPT, worker jobs and results.
///
/// Written without data protection (class D, `NSFileProtectionNone`). The helper
/// is a system service that starts at boot, before anyone unlocks the device
/// (launchd on the palera1n route, right after checkra1n on the iOS 12-14
/// route), and must be able to read and update its journal at any time to
/// report or continue an operation. Foundation otherwise writes class C
/// (`CompleteUntilFirstUserAuthentication`), which iOS refuses to open until the
/// first unlock after a boot. The journal holds partition geometry and step
/// state, no user data, and stays in a root-only (0700) folder with 0600 files.
public enum DeviceJournal {
    #if os(iOS)
    public static let writing: Data.WritingOptions = [.atomic, .noFileProtection]
    #else
    public static let writing: Data.WritingOptions = [.atomic]
    #endif

    public static func write<T: Encodable>(_ value: T, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(value).write(to: url, options: writing)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw ResizeError("Cannot confirm the operation journal was saved.") }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw ResizeError("Cannot synchronize the operation journal.") }
    }

    /// Moves files an earlier helper wrote with Foundation's default protection
    /// (class C) to class D. Only possible once they are readable, after the
    /// first unlock; the helper waits for it (`FirstUnlock`) before it starts.
    public static func unprotect(_ directory: URL) {
        #if os(iOS)
        let manager = FileManager.default
        var paths = [directory.path]
        if let walker = manager.enumerator(atPath: directory.path) {
            while let relative = walker.nextObject() as? String { paths.append(directory.appendingPathComponent(relative).path) }
        }
        for path in paths {
            if (try? manager.attributesOfItem(atPath: path)[.protectionKey] as? FileProtectionType) != FileProtectionType.none {
                try? manager.setAttributes([.protectionKey: FileProtectionType.none], ofItemAtPath: path)
            }
        }
        #endif
    }
}

/// Whether the device was unlocked since it booted. Until then iOS keeps every
/// file of protection class C (Foundation's default) closed, so the helper waits
/// for it before it touches its journal or publishes its socket and token. The
/// app cannot run before then either.
public enum FirstUnlock {
    /// true or false; nil when MobileKeyBag cannot answer (then nothing waits).
    public static func happened() -> Bool? {
        #if os(iOS)
        guard let library = dlopen("/System/Library/PrivateFrameworks/MobileKeyBag.framework/MobileKeyBag", RTLD_NOW),
              let symbol = dlsym(library, "MKBDeviceUnlockedSinceBoot") else { return nil }
        typealias Query = @convention(c) () -> Int32
        let answer = unsafeBitCast(symbol, to: Query.self)()
        return answer < 0 ? nil : answer == 1
        #else
        return true
        #endif
    }

    /// Returns once the device was unlocked since boot, or at once when that
    /// cannot be asked. No deadline: it waits for the user, however long that
    /// takes, instead of failing and leaving nothing to restart the helper.
    public static func wait(poll: TimeInterval = 1, query: () -> Bool? = happened,
                            sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
                            log: (String) -> Void = { print($0); fflush(stdout) }) {
        var logged = false
        while query() == false {
            if !logged { log("Resize APFS helper: waiting for the first unlock since boot"); logged = true }
            sleep(poll)
        }
        if logged { log("Resize APFS helper: unlocked since boot") }
    }
}
