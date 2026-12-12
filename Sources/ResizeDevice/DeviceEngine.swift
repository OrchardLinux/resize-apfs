import Foundation
import Darwin
import ResizeCore
import NativeSystem

/// The helper's operation state. iOS 12 has no Swift concurrency, so this is a
/// class guarded by one lock instead of an actor. The lock is released exactly
/// where the actor used to suspend (disk inspections, the worker heartbeat
/// sleep); everything between those points runs as one locked step, as it ran
/// isolated on the actor. Blocking disk reads therefore never hold the lock, and
/// status requests stay answerable while an inspection or the worker runs.
public final class DeviceEngine: @unchecked Sendable {
    private struct Record: Codable {
        var operation: ResizeCore.Operation
        var workerJob: URL?
        var bootIdentity: String
    }
    private let source: DeviceSource
    private let directory: URL
    private let executable: String
    private let lock = NSRecursiveLock()
    private var record: Record?
    private var inspection: DeviceInspection?
    private var inspectionError = "Inspecting disk0; no storage changes have started."
    private var pending: [UUID: (ResizePlan, GPTImage)] = [:]
    private var executing = false
    private var sampling = false
    private var inheritedOperation = false
    /// A snapshot removal or creation is in progress; no plan or start meanwhile.
    private var snapshotting = false
    /// The system snapshot's newest scanned state. The on-disk scan is expensive,
    /// so refresh repeats it at most once a minute; every inspection shows it.
    private var snapshots = SnapshotScan()
    private var snapshotScannedAt: Date?
    /// The update snapshot was renamed to orig-fs and the device restarts: no new
    /// mutation, and no scan, which would still see / mounted from the old name.
    private var restarting: SystemSnapshot?
    /// Runs just before the restart that follows a rename (the session takes its app
    /// off the Home Screen, which would not open without checkra1n).
    public var beforeRestart: (() -> Void)?
    /// Diagnostic lines for the helper's own log (each snapshot check, with what it read).
    public var log: ((String) -> Void)?
    /// Holders of the quiet disk (`keepsDiskQuiet`); its own lock, so asking never
    /// waits for an engine step.
    private let quietLock = NSLock()
    private var quietHolders = 0

    /// True while an APFS call is in flight (a shrink step's resize, a snapshot
    /// removal, creation or rename) or the engine waits for a quiet disk before one
    /// (`QuietGate`). Nothing that touches the disk may run then: an APFS call that
    /// waits for the storage driver while a file write needs the lock it holds
    /// deadlocks iOS until the watchdog restarts it (tools#283). `refresh` does
    /// nothing meanwhile; a helper keeps its own files (status, log) unwritten and
    /// answers from what it holds in memory.
    public var keepsDiskQuiet: Bool {
        quietLock.lock(); defer { quietLock.unlock() }
        return quietHolders > 0
    }
    private func beginQuiet() { quietLock.lock(); quietHolders += 1; quietLock.unlock() }
    private func endQuiet() { quietLock.lock(); quietHolders = max(0, quietHolders - 1); quietLock.unlock() }

    /// Writes out what the system has cached, then makes the APFS call with no
    /// write of ours pending. Never on a fixture (the host's disks are not ours).
    private func flushBeforeCall() {
        if !source.isFixture { Darwin.sync() }
    }

    /// A snapshot call, made on a quiet disk (`keepsDiskQuiet`).
    private func quietCall(_ call: () -> Int32) -> Int32 {
        beginQuiet(); defer { endQuiet() }
        flushBeforeCall()
        return call()
    }

    public init(source: DeviceSource, directory: URL, executable: String) throws {
        self.source = source; self.directory = directory; self.executable = executable
        let state = directory.appendingPathComponent("operation.json")
        DeviceJournal.unprotect(directory)
        if FileManager.default.fileExists(atPath: state.path) {
            record = try JSONDecoder().decode(Record.self, from: Data(contentsOf: state))
            if let saved = record, OperationHistory.restoringCompletion(saved.operation) != saved.operation {
                record?.operation = OperationHistory.restoringCompletion(saved.operation)
                try DeviceJournal.write(record!, to: state)
            }
            if record?.operation.status == .running {
                record?.operation.status = .unknown
                record?.operation.workerPID = nil
                record?.operation.message = "The supervising helper restarted. A prior worker may still be running. No resize or partition write has been retried."
                if record?.operation.currentStep == .shrinkAPFS, let step = record?.operation.apfsStep {
                    record?.operation.message = "The supervising helper restarted during APFS shrink \(step.label.lowercased()) (\(Capacity.gb(step.fromBytes)) to \(Capacity.gb(step.targetBytes))). A prior worker may still be running. No resize or partition write has been retried."
                }
                inheritedOperation = true
                try DeviceJournal.write(record!, to: state)
            } else if record?.operation.status == .unknown {
                // An outcome left unknown (by this helper or an earlier one) is checked
                // again like one inherited from a restart: after the device restarts,
                // fresh metadata decide, so a restart always clears it. Without this a
                // saved unknown outcome refused every new plan forever, restarts included.
                inheritedOperation = true
            }
        }
    }

    private func sync<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock(); defer { lock.unlock() }
        return try body()
    }

    public func refresh() {
        // No inspection reads the disk while an APFS call is in flight (keepsDiskQuiet).
        if keepsDiskQuiet { return }
        autoreleasepool {
        let flags: (minimum: Bool, snapshots: Bool)? = sync {
            guard !sampling else { return nil }
            sampling = true
            let idle = record?.operation.status != .running && !snapshotting
            let due = restarting == nil && (snapshotScannedAt.map { Date().timeIntervalSince($0) >= 60 } ?? true)
            return (record?.operation.status != .running, idle && due)
        }
        guard let flags else { return }
        let source = source
        let result: Result<DeviceInspection, Error>
        let started = Date()
        do {
            var latest = try DeviceInspector.inspect(source, queryMinimum: flags.minimum)
            if flags.snapshots { SystemSnapshots.fill(source, &latest, log: log) }
            result = .success(latest)
        } catch { result = .failure(error) }
        sync {
            switch result {
            case .success(let latest):
                // A scan a snapshot change overtook is dropped; accept shows the newer one.
                if flags.snapshots, snapshots.offer(system: latest.layout.systemSnapshot, volumes: latest.layout.snapshotVolumes, startedAt: started) {
                    snapshotScannedAt = Date()
                }
                accept(latest)
                if inheritedOperation, var saved = record {
                    let result = saved.workerJob.flatMap { try? Data(contentsOf: DeviceWorker.resultURL(for: $0)) }
                        .flatMap { try? JSONDecoder().decode(WorkerResult.self, from: $0) }
                    let job = saved.workerJob.flatMap { try? Data(contentsOf: $0) }
                        .flatMap { try? JSONDecoder().decode(DeviceJob.self, from: $0) }
                    let returned = result != nil && result?.jobID == job?.id
                    let differentBoot = saved.bootIdentity != Self.bootIdentity()
                    if (returned && result?.outcome != .unknown) || differentBoot {
                        saved.operation.status = .stopped
                        saved.operation.workerPID = nil
                        saved.operation.message = differentBoot
                            ? "The device restarted after the previous operation. Current APFS and GPT metadata were inspected. Review a new plan; no old operation was repeated."
                            : "The previous worker returned after the helper restarted. Current metadata were inspected, but remaining stages were not run. Review any further changes."
                        if saved.operation.currentStep == .shrinkAPFS, let step = saved.operation.apfsStep {
                            saved.operation.message! += " The helper had started APFS shrink \(step.label.lowercased()) (\(Capacity.gb(step.fromBytes)) to \(Capacity.gb(step.targetBytes))); APFS now measures \(Capacity.gb(latest.layout.containerBytes)), and the approved target is \(Capacity.gb(saved.operation.plan.targetBytes))."
                        }
                        record = saved; inheritedOperation = false
                        try? persist()
                    }
                }
            case .failure(let error): inspectionError = error.localizedDescription
            }
            sampling = false
        }
        }
    }

    public func snapshot() throws -> ServiceSnapshot {
        try sync { try currentSnapshot() }
    }

    public func plan(_ request: PlanRequest) throws -> ResizePlan {
        try sync {
            try ensureIdle()
            guard self.source.writesEnabled else { throw ResizeError("This overlay permits inspection only. Use a write-enabled overlay to resize storage.") }
        }
        let source = source
        let fresh = try DeviceInspector.inspect(source)
        return try sync {
            try ensureIdle()
            let plan = try Planner.make(request, on: fresh.layout)
            // Validate that the intended slot and every raw entry are supported before
            // offering a review, not only after the long APFS resize has finished.
            try DeviceEngine.preflight(plan, gpt: fresh.gpt, layout: fresh.layout)
            if pending.count >= 16 { pending.removeAll() }
            pending[plan.id] = (plan, fresh.gpt)
            accept(fresh)
            return plan
        }
    }

    /// The GPT writes `plan` makes, tried on the current table in the order the
    /// worker makes them: the boundary move that also removes the partitions
    /// approved for erasing, then the new Linux entry. Without the removal, a
    /// growth over those partitions would be refused here as an overlap.
    public static func preflight(_ plan: ResizePlan, gpt: GPTImage, layout: StorageLayout) throws {
        let addition = plan.after.partitions.first { candidate in !layout.partitions.contains(where: { $0.id == candidate.id }) }
        let moved = try gpt.changingEnd(partitionID: layout.backingPartitionID, to: plan.after.apfs.lastLBA,
                                        removing: plan.request.replacing)
        if let addition {
            _ = try moved.changingEnd(partitionID: layout.backingPartitionID, to: plan.after.apfs.lastLBA, adding: addition)
        }
    }

    public func start(_ request: StartRequest) throws -> ServiceSnapshot {
        try sync {
            if record?.operation.requestID == request.requestID { return try currentSnapshot() }
            try ensureIdle()
            guard source.writesEnabled, let (plan, _) = pending[request.planID],
                  plan.before.revision == inspection?.layout.revision else {
                throw ResizeError("The reviewed plan expired or storage changed. No mutation was started.")
            }
            let now = Date()
            let operation = ResizeCore.Operation(id: UUID(), requestID: request.requestID, plan: plan, status: .running,
                                                  stepIndex: 0, completedSteps: [], startedAt: now, stepStartedAt: now,
                                                  lastConfirmedAt: nil, observedCapacityBytes: inspection?.layout.containerBytes,
                                                  observedAt: inspection?.observedAt, workerPID: nil, message: nil)
            record = Record(operation: operation, workerJob: nil, bootIdentity: Self.bootIdentity())
            // Persist authorization and the exact original GPT before any worker exists.
            do {
                try DeviceJournal.write(inspection!.gpt, to: directory.appendingPathComponent("backups/\(operation.id.uuidString).gpt.json"))
                try persist()
            } catch {
                record?.operation.status = .stopped
                record?.operation.message = "The authorization record could not be saved. No worker was started: " + error.localizedDescription
                try? persist()
                throw error
            }
            pending.removeAll()
            executing = true
            // The operation runs on its own thread; it waits for this lock, so it
            // starts once the accepted snapshot below has been taken.
            Thread { [self] in perform() }.start()
            return try currentSnapshot()
        }
    }

    /// Asks a stepwise shrink to end after the step now running. A request that no
    /// longer applies (the last step runs, or the operation ended) changes nothing;
    /// the answer shows which. Nothing is written here: while a step runs, APFS may
    /// hold the filesystem, and a write would keep status requests waiting with it.
    /// The next journal write records the request, and a helper that dies before
    /// that starts no further step anyway.
    public func stop(_ request: StopRequest) throws -> ServiceSnapshot {
        try sync {
            if let operation = record?.operation, operation.id == request.operationID, operation.canStop {
                record?.operation.stopRequested = true
            }
            return try currentSnapshot()
        }
    }

    /// The user closed the page of a finished operation. Written to the journal, so the page
    /// stays closed for every copy of the app and after a restart; an operation that still
    /// runs, or whose outcome is unknown, is not closed.
    public func acknowledge(_ request: AcknowledgeRequest) throws -> ServiceSnapshot {
        try sync {
            if let operation = record?.operation, operation.id == request.operationID,
               operation.status == .completed || operation.status == .stopped, operation.acknowledged != true {
                record?.operation.acknowledged = true
                try DeviceJournal.write(record!, to: directory.appendingPathComponent("operation.json"))
            }
            return try currentSnapshot()
        }
    }

    public func removeSnapshot(_ request: SnapshotRequest) throws -> ServiceSnapshot { try changeSnapshot(request, remove: true) }

    /// Renames iOS's update snapshot, which a stock checkra1n boot mounts as /, to
    /// orig-fs, as checkra1n's Install Cydia does, then restarts the device: without
    /// a snapshot of that name iOS boots the live system volume, and orig-fs can then
    /// be removed. Only the snapshot iOS runs from (`SystemSnapshots.running`), and
    /// only when the boot data names that same snapshot. A live system volume mounted
    /// read-only (checkra1n 0.12.4) is remounted writable first, and nothing else is
    /// written to it. If anything does not hold, nothing is renamed and the device
    /// does not restart.
    public func renameSnapshot(_ request: SnapshotRequest) throws -> ServiceSnapshot {
        try sync {
            try ensureIdle()
            guard self.source.writesEnabled, !self.source.isFixture else { throw ResizeError("This helper permits inspection only. The snapshot was not renamed.") }
            guard SystemSnapshots.applicable else { throw ResizeError("This iOS version has no snapshot to manage here.") }
            snapshotting = true
        }
        defer { sync { snapshotting = false } }
        let source = source
        var fresh = try DeviceInspector.inspect(source)
        SystemSnapshots.fill(source, &fresh, log: log)
        guard fresh.layout.revision == request.revision else { throw ResizeError("Storage changed. Inspect it again; the snapshot was not renamed.") }
        guard let system = fresh.layout.systemSnapshot, system.renamable, system.name == request.name else {
            throw ResizeError("iOS no longer runs from \(request.name). Nothing was renamed.")
        }
        guard SystemSnapshots.bootSnapshot() == system.name else {
            throw ResizeError("iOS runs from \(system.name), but its boot data names another snapshot. Nothing was renamed, and the device does not restart.")
        }
        let target = SystemSnapshot.originalName
        guard let before = SystemSnapshots.mounted(), before.contains(system.name) else {
            throw ResizeError("The system volume's snapshots could not be listed. Nothing was renamed.")
        }
        guard !before.contains(target) else { throw ResizeError("A snapshot \(target) already exists. Nothing was renamed.") }
        // checkra1n 0.12.4 mounts the live system volume read-only over its ramdisk; the
        // rename needs it writable, as Odysseyra1n's bootstrap remounts it first.
        let writable = raf_make_root_writable()
        guard writable == 0 else {
            throw ResizeError("The system volume could not be made writable: \(String(cString: strerror(writable))). Nothing was renamed, and the device does not restart.")
        }
        let status = quietCall { raf_rename_snapshot(SystemSnapshots.mount, system.name, target) }
        guard status == 0 else {
            throw ResizeError("Renaming the snapshot failed: \(String(cString: strerror(status))). Nothing was changed, and the device does not restart.")
        }
        guard let after = SystemSnapshots.mounted(), after.contains(target), !after.contains(system.name) else {
            throw ResizeError("The rename reported success, but the snapshot list does not show \(target). The device does not restart; inspect it before going on.")
        }
        let pending = SystemSnapshot(present: true, removable: false, heldBytes: system.heldBytes, restartPending: true)
        let snapshot: ServiceSnapshot = try sync {
            restarting = pending
            return try currentSnapshot()
        }
        // The app shows that the device restarts before it goes.
        Thread { [self] in
            Thread.sleep(forTimeInterval: 3)
            beforeRestart?()
            let status = raf_restart()
            fputs("Resize APFS helper: restart failed: \(String(cString: strerror(status)))\n", stderr)
        }.start()
        return snapshot
    }
    public func takeSnapshot(_ request: SnapshotRequest) throws -> ServiceSnapshot { try changeSnapshot(request, remove: false) }

    /// Removes or creates the system snapshot, as its own mutation: refused while
    /// an operation runs, for a stale view, or when a fresh check of the mounted
    /// list and the on-disk metadata disagrees with the request. Afterwards the
    /// disk is inspected again, so iOS's minimum query reports the new limit: after
    /// a removal only once the snapshot is gone from the mounted list and the
    /// on-disk metadata (`awaitRemoval`), read uncached, so the answer never comes
    /// from a scan of the storage as it was before.
    private func changeSnapshot(_ request: SnapshotRequest, remove: Bool) throws -> ServiceSnapshot {
        try sync {
            try ensureIdle()
            guard self.source.writesEnabled, !self.source.isFixture else { throw ResizeError("This helper permits inspection only. The snapshot was not changed.") }
            guard SystemSnapshots.applicable else { throw ResizeError("This iOS version has no snapshot to manage here.") }
            snapshotting = true
        }
        defer { sync { snapshotting = false } }
        let source = source
        var fresh = try DeviceInspector.inspect(source)
        // Only the removal decision reads uncached and consistently: a buffered read can
        // show stale metadata and refuse a removable orig-fs (tools#186).
        SystemSnapshots.fill(source, &fresh, consistent: remove, log: log)
        guard fresh.layout.revision == request.revision else { throw ResizeError("Storage changed. Inspect it again; the snapshot was not changed.") }
        guard let system = fresh.layout.systemSnapshot, system.name == request.name else {
            throw ResizeError("The snapshot \(request.name) could not be checked. It was not changed.")
        }
        // checkra1n 0.12.4 mounts the live system volume read-only; removing or taking
        // a snapshot needs it writable, as for the rename.
        let writable = raf_make_root_writable()
        guard writable == 0 else {
            throw ResizeError("The system volume could not be made writable: \(String(cString: strerror(writable))). The snapshot was not changed.")
        }
        let status: Int32
        if remove {
            guard system.present else { throw ResizeError("There is no snapshot \(system.name) to remove.") }
            guard system.removable else {
                throw ResizeError("\(system.reason ?? "\(system.name) could not be confirmed as removable.") It was not removed.")
            }
            status = quietCall { raf_delete_snapshot(SystemSnapshots.mount, system.name) }
        } else {
            guard !system.present else { throw ResizeError("A snapshot \(system.name) already exists.") }
            status = quietCall { raf_create_snapshot(SystemSnapshots.mount, system.name) }
        }
        guard status == 0 else {
            throw ResizeError("\(remove ? "Removing" : "Taking") the snapshot \(system.name) failed: \(String(cString: strerror(status))). Nothing else was changed.")
        }
        if remove { awaitRemoval(of: system.name, in: fresh) }
        // The snapshot changed what APFS can shrink to: ask again.
        DeviceInspector.forgetMinimum()
        let started = Date()
        var after = try DeviceInspector.inspect(source)
        SystemSnapshots.fill(source, &after, consistent: remove, log: log)
        return try sync {
            // A refresh may have landed meanwhile with a later inspection, which accept
            // keeps; it still shows this scan, not the state from before the change.
            snapshots.offer(system: after.layout.systemSnapshot, volumes: after.layout.snapshotVolumes, startedAt: started)
            snapshotScannedAt = Date()
            accept(after)
            return try currentSnapshot()
        }
    }

    /// Waits, a bounded time, until APFS has let a removed snapshot go: the call
    /// returns before the mounted list and the on-disk metadata stop listing it,
    /// and a scan then still found it, with APFS's old minimum (a J71 on iPadOS
    /// 12.5.8, 3 December 2026, answered so). Up to 30 s for the list, then up to
    /// six uncached reads 3 s apart for the metadata; the rescan follows either
    /// way and reports what it finds.
    private func awaitRemoval(of name: String, in inspection: DeviceInspection) {
        let source = source
        let unlisted = SystemSnapshots.waitUntilGone(attempts: 30, pause: 1) { SystemSnapshots.mounted()?.contains(name) ?? true }
        let unrecorded = unlisted && SystemSnapshots.waitUntilGone(attempts: 6, pause: 3) {
            guard let report = try? SystemSnapshots.report(source, inspection, consistent: true).report else { return true }
            return report.volumes.contains { $0.snapshots.contains { $0.name == name } }
        }
        log?("snapshots: after removing \(name): gone from the mounted list \(unlisted), from the on-disk metadata \(unrecorded)")
    }

    /// True while an operation this journal started is running, or its worker
    /// process is still alive. Used by `--operation-active`, which runs while
    /// the session helper holds the journal lock, so it reads the journal file.
    public static func operationActive(directory: URL) -> Bool {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("operation.json")),
              let saved = try? JSONDecoder().decode(Record.self, from: data) else { return false }
        if saved.operation.status == .running { return true }
        if let pid = saved.operation.workerPID, pid > 0, kill(pid, 0) == 0 || errno == EPERM { return true }
        return false
    }

    private func perform() {
        defer { sync { executing = false } }
        enum LoopOutcome { case next, done, abort }
        do {
            while true {
                let outcome: LoopOutcome = try autoreleasepool {
                    let next: (Record, OperationStep)? = sync {
                        guard let saved = record, saved.operation.status == .running, let step = saved.operation.currentStep else { return nil }
                        return (saved, step)
                    }
                    guard let (saved, step) = next else { return .done }
                    let source = source
                    let before = try DeviceInspector.inspect(source, queryMinimum: step == .checking || step.isResize, minimumMaxAge: 0)
                    let plan = saved.operation.plan
                    if step == .shrinkAPFS {
                        guard try shrinkAPFSInSteps(saved, first: before) else { return .abort }
                    } else if [.expandPartition, .shrinkPartition, .growAPFS, .createLinux].contains(step) {
                        try sync {
                            guard let current = record, current.operation.id == saved.operation.id else { throw ResizeError("Operation ownership changed.") }
                            accept(before)
                        }
                        let job = DeviceJob(source: source, step: step, plan: plan, expectedGPT: before.gpt,
                                            expectedContainerBytes: before.layout.containerBytes)
                        let result = try run(job)
                        if result.outcome != .success {
                            stopAfterWorker(result)
                            return .abort
                        }
                        let after = try DeviceInspector.inspect(source, queryMinimum: false)
                        try sync {
                            if step.isResize {
                                guard after.layout.containerBytes == plan.targetBytes, after.gpt == before.gpt else {
                                    throw ResizeError("The resize call returned, but independent APFS/GPT readback did not match the plan.")
                                }
                            } else {
                                let addition = step == .createLinux ? plan.after.partitions.first { candidate in !before.layout.partitions.contains(where: { $0.id == candidate.id }) } : nil
                                let expected = try before.gpt.changingEnd(partitionID: before.layout.backingPartitionID,
                                                                         to: step == .createLinux ? before.layout.apfs.lastLBA : plan.after.apfs.lastLBA,
                                                                         adding: addition,
                                                                         removing: step == plan.removalStep ? plan.request.replacing : [])
                                guard after.gpt == expected else { throw ResizeError("The GPT worker returned, but independent readback did not match.") }
                            }
                            accept(after)
                            try completeStep(step)
                        }
                        // The grown GPT is on disk and verified: ask the kernel to read it again,
                        // so the grow can find the larger partition without a restart. The grow
                        // step checks the visible size itself, exactly as without this.
                        if step == .expandPartition, !source.isFixture {
                            PartitionReprobe.attempt(partition: after.layout.apfs.bsdName, target: UInt64(plan.targetBytes),
                                                     journal: directory)
                        }
                    } else {
                        try sync {
                            guard let current = record, current.operation.id == saved.operation.id else { throw ResizeError("Operation ownership changed.") }
                            accept(before)
                            if step == .checking {
                                guard before.layout.revision == plan.before.revision,
                                      before.layout.diskID == plan.before.diskID,
                                      before.layout.containerID == plan.before.containerID else {
                                    throw ResizeError("Storage changed after authorization. No worker was started.")
                                }
                                _ = try Planner.make(plan.request, on: before.layout)
                            } else if step == .verifyAPFS {
                                guard before.layout.containerBytes == plan.targetBytes else { throw ResizeError("APFS capacity did not match the approved target.") }
                            } else if step == .verifyPartition {
                                guard before.layout.backingBytes == plan.targetBytes else { throw ResizeError("The backing-partition update could not be verified.") }
                            } else if step == .verifyLayout {
                                let originalGPT = try tryOriginalGPT(saved.operation.id)
                                guard before.layout.containerBytes == plan.targetBytes, before.layout.backingBytes == plan.targetBytes,
                                      Partition.same(before.layout.partitions, plan.after.partitions),
                                      before.gpt.mbr == originalGPT.mbr else {
                                    throw ResizeError("The final layout does not match the approved plan.")
                                }
                            }
                            try completeStep(step)
                        }
                    }
                    return .next
                }
                if outcome == .done { break }
                if outcome == .abort { return }
            }
            try autoreleasepool {
                let source = source
                DeviceInspector.forgetMinimum()
                let final = try DeviceInspector.inspect(source)
                try sync {
                    snapshotScannedAt = nil
                    accept(final)
                    record?.operation.status = .completed
                    record?.operation.message = OperationHistory.completedMessage
                    try persist()
                }
            }
        } catch {
            autoreleasepool {
                sync {
                    record?.operation.status = .unknown
                    record?.operation.workerPID = nil
                    record?.operation.message = error.localizedDescription + " No remaining stage was attempted."
                    try? persist()
                }
            }
        }
    }

    /// Shrinks APFS in calls that each relocate a bounded amount of data
    /// (`ShrinkSteps`), ending exactly at the plan's target. Each call is
    /// checked by the worker against a fresh inspection and APFS's minimum, and
    /// read back independently before the next; the journal records the step
    /// before its worker is released, and no step is ever repeated. Returns
    /// false when a step stopped the operation (already recorded).
    private func shrinkAPFSInSteps(_ saved: Record, first: DeviceInspection) throws -> Bool {
        let plan = saved.operation.plan
        let source = source
        var before = first
        var budget = ShrinkSteps.firstBudget
        var number = 0
        var previousSeconds: Double?
        while before.layout.containerBytes > plan.targetBytes {
            let keepGoing: Bool = try autoreleasepool {
                if sync({ record?.operation.stopRequested == true }) {
                    try endStopped(saved, before: before, steps: number)
                    return false
                }
                // From the wait for a quiet disk to the end of the step's APFS call,
                // nothing of ours touches the disk (keepsDiskQuiet).
                beginQuiet()
                var quiet = true
                defer { if quiet { endQuiet() } }
                if !source.isFixture {
                    log?("APFS shrink: waiting for a quiet disk before step \(number + 1)")
                    let outcome = QuietGate.wait(uptime: DiskQuiet.uptime,
                                                 now: { ProcessInfo.processInfo.systemUptime },
                                                 sample: DiskQuiet.sample,
                                                 sleep: { Thread.sleep(forTimeInterval: $0) },
                                                 cancelled: { [self] in sync { record?.operation.stopRequested == true } },
                                                 // The engine is at work: the app's liveness line stays current.
                                                 tick: { [self] in sync { record?.operation.lastConfirmedAt = Date() } })
                    log?("APFS shrink: " + QuietGate.describe(outcome))
                    if case .cancelled = outcome {
                        endQuiet(); quiet = false
                        try endStopped(saved, before: before, steps: number)
                        return false
                    }
                }
                if number > 0 {
                    sleep(ShrinkSteps.pauseSeconds)
                    let rested = try DeviceInspector.inspect(source, queryMinimum: false)
                    guard rested.gpt == before.gpt, rested.layout.containerBytes == before.layout.containerBytes,
                          rested.layout.containerID == before.layout.containerID else {
                        throw ResizeError("Storage changed between APFS shrink steps. No further step was started.")
                    }
                    before = rested
                }
                let map = DeviceInspector.spaceMap(source, matching: before)
                let target = ShrinkSteps.nextTarget(from: before.layout.containerBytes, to: plan.targetBytes, map: map, budget: budget)
                let progress = APFSStepProgress(number: number + 1,
                                                plannedCount: number + 1 + ShrinkSteps.count(from: target, to: plan.targetBytes, map: map, budget: budget),
                                                fromBytes: before.layout.containerBytes, targetBytes: target,
                                                dataBudgetBytes: map == nil ? nil : budget, previousCallSeconds: previousSeconds)
                // One locked step: a stop is either seen here, before the step exists, or
                // asked for while the step shown to the user is this one.
                let stopping: Bool = try sync {
                    guard let current = record, current.operation.id == saved.operation.id else { throw ResizeError("Operation ownership changed.") }
                    if current.operation.stopRequested == true { return true }
                    accept(before)
                    record?.operation.apfsStep = progress
                    record?.operation.stepStartedAt = Date()
                    try persist()
                    return false
                }
                if stopping {
                    try endStopped(saved, before: before, steps: number)
                    return false
                }
                number += 1
                let job = DeviceJob(source: source, step: .shrinkAPFS, plan: plan, expectedGPT: before.gpt,
                                    expectedContainerBytes: before.layout.containerBytes, apfsTargetBytes: target)
                let began = ProcessInfo.processInfo.systemUptime
                var result = try run(job)
                endQuiet(); quiet = false
                let seconds = result.callSeconds ?? (ProcessInfo.processInfo.systemUptime - began)
                let stepName = "APFS shrink \(progress.label.lowercased()) (\(Capacity.gb(progress.fromBytes)) to \(Capacity.gb(target)))"
                if result.outcome != .success {
                    if number > 1 {
                        result.message = "\(stepName): \(result.message) Earlier steps completed and were verified; the approved target \(Capacity.gb(plan.targetBytes)) was not reached."
                    }
                    stopAfterWorker(result)
                    return false
                }
                let after = try DeviceInspector.inspect(source, queryMinimum: false)
                guard after.layout.containerBytes == target, after.gpt == before.gpt else {
                    throw ResizeError("\(stepName): the resize call returned, but independent APFS/GPT readback did not match the step.")
                }
                budget = ShrinkSteps.adjustedBudget(budget, afterCallSeconds: seconds)
                previousSeconds = seconds
                try sync {
                    accept(after)
                    record?.operation.apfsStep?.previousCallSeconds = seconds
                    try persist()
                }
                before = after
                return true
            }
            if !keepGoing { return false }
        }
        try sync {
            guard before.layout.containerBytes == plan.targetBytes else {
                throw ResizeError("The resize call returned, but independent APFS/GPT readback did not match the plan.")
            }
            accept(before)
            try completeStep(.shrinkAPFS)
        }
        return true
    }

    /// Ends the shrink between two steps, as the user asked: the layout is inspected
    /// once more and must still be what the last step left.
    private func endStopped(_ saved: Record, before: DeviceInspection, steps: Int) throws {
        let source = source
        DeviceInspector.forgetMinimum()
        let final = try DeviceInspector.inspect(source)
        guard final.gpt == before.gpt, final.layout.containerBytes == before.layout.containerBytes,
              final.layout.containerID == before.layout.containerID else {
            throw ResizeError("Storage changed after the last APFS shrink step. No further step was started.")
        }
        try sync {
            guard let current = record, current.operation.id == saved.operation.id else { throw ResizeError("Operation ownership changed.") }
            snapshotScannedAt = nil
            accept(final)
            record?.operation.endStopped(on: final.layout, steps: steps)
            try persist()
        }
    }

    /// Caller holds the lock.
    private func completeStep(_ step: OperationStep) throws {
        record?.operation.completedSteps.append(step)
        record?.operation.stepIndex += 1
        record?.operation.stepStartedAt = Date()
        record?.operation.workerPID = nil
        record?.workerJob = nil
        try persist()
    }

    private func run(_ job: DeviceJob) throws -> WorkerResult {
        let url = directory.appendingPathComponent("jobs/\(job.id.uuidString).job.json")
        enum Launch { case released(pid_t), refused(Int32) }
        // From the journal write before the release until the worker exits, nothing
        // of ours touches the disk but that write (keepsDiskQuiet).
        beginQuiet()
        defer { endQuiet() }
        let launch: Launch = try sync {
            try DeviceJournal.write(job, to: url)
            record?.workerJob = url
            try persist()
            var pid: pid_t = 0, releaseFD: Int32 = -1
            let status = raf_spawn_worker(executable, url.path, &pid, &releaseFD)
            guard status == 0 else { return .refused(status) }
            // Closing the gate unreleased makes the waiting child exit without mutating.
            defer { close(releaseFD) }
            record?.operation.workerPID = pid
            record?.operation.lastConfirmedAt = Date()
            // The child is waiting on a pipe. Finish disk-backed journal writes
            // before releasing it into Apple's potentially filesystem-freezing call,
            // and write out everything cached: the call starts with no write pending.
            try persist()
            flushBeforeCall()
            guard raf_release_worker(releaseFD) == 0 else { throw ResizeError("Could not release the prepared worker.") }
            return .released(pid)
        }
        let pid: pid_t
        switch launch {
        case .refused(let status):
            return WorkerResult(jobID: job.id, outcome: .refused, message: "Could not start the worker: \(String(cString: strerror(status))).")
        case .released(let spawned): pid = spawned
        }
        while true {
            let finished: WorkerResult? = sync {
                var exitStatus: Int32 = 0
                let state = raf_poll_worker(pid, &exitStatus)
                if state != 0 {
                    record?.operation.workerPID = nil
                    guard state == 1, exitStatus == 0,
                          let data = try? Data(contentsOf: DeviceWorker.resultURL(for: url)),
                          let result = try? JSONDecoder().decode(WorkerResult.self, from: data), result.jobID == job.id else {
                        return WorkerResult(jobID: job.id, outcome: .unknown,
                                            message: "The worker exited without a valid completion record. Its operation may have changed storage.")
                    }
                    return result
                }
                // A real waitpid observation of our own live child, not a UI timer.
                record?.operation.lastConfirmedAt = Date()
                return nil
            }
            if let finished { return finished }
            usleep(500_000)
        }
    }

    private func stopAfterWorker(_ result: WorkerResult) {
        sync {
            snapshotScannedAt = nil
            record?.operation.workerPID = nil
            record?.operation.message = result.message
        }
        let source = source
        DeviceInspector.forgetMinimum()
        do {
            let observed = try DeviceInspector.inspect(source)
            sync {
                accept(observed)
                record?.operation.status = result.outcome == .unknown ? .unknown : .stopped
                try? persist()
            }
        } catch {
            sync {
                record?.operation.status = .unknown
                record?.operation.message = result.message + " Current metadata could not be verified: " + error.localizedDescription
                try? persist()
            }
        }
    }
    // The helpers below are called with the lock held.
    private func currentSnapshot() throws -> ServiceSnapshot {
        guard let inspection else { throw ResizeError(inspectionError) }
        // A completed operation the layout has moved on from is history, not news.
        var layout = inspection.layout
        if let restarting { layout.systemSnapshot = restarting }
        return ServiceSnapshot(mode: source.isFixture ? "fixture" : "device", layout: layout,
                               operation: OperationHistory.reported(record?.operation, on: layout))
    }
    private func accept(_ latest: DeviceInspection) {
        if inspection == nil || latest.observedAt >= inspection!.observedAt {
            inspection = latest
            record?.operation.observedCapacityBytes = latest.layout.containerBytes
            record?.operation.observedAt = latest.observedAt
        }
        // Whichever inspection is kept shows the newest snapshot scan (SnapshotScan).
        if inspection != nil { snapshots.apply(to: &inspection!.layout) }
    }
    private func ensureIdle() throws {
        guard !executing, !snapshotting, restarting == nil, record?.operation.status != .running, record?.operation.status != .unknown else {
            throw ResizeError("An operation is active or its outcome is unknown. No new mutation is allowed.")
        }
    }
    private func persist() throws {
        if let record { try DeviceJournal.write(record, to: directory.appendingPathComponent("operation.json")) }
    }
    private func tryOriginalGPT(_ id: UUID) throws -> GPTImage {
        try JSONDecoder().decode(GPTImage.self, from: Data(contentsOf: directory.appendingPathComponent("backups/\(id.uuidString).gpt.json")))
    }
    /// Identifies the current kernel boot. Prefer `kern.bootsessionuuid`,
    /// which stays constant for the entire boot; `kern.boottime` shifts when
    /// NTP adjusts the wall clock, which would make a helper restart look
    /// like a device reboot.
    public static func bootIdentity() -> String {
        var uuidLength = 0
        if sysctlbyname("kern.bootsessionuuid", nil, &uuidLength, nil, 0) == 0, uuidLength > 1, uuidLength < 128 {
            var buffer = [CChar](repeating: 0, count: uuidLength)
            if sysctlbyname("kern.bootsessionuuid", &buffer, &uuidLength, nil, 0) == 0 {
                let uuid = String(cString: buffer).trimmingCharacters(in: .whitespacesAndNewlines)
                if !uuid.isEmpty { return uuid }
            }
        }
        var time = timeval(), timeLength = MemoryLayout<timeval>.size
        guard sysctlbyname("kern.boottime", &time, &timeLength, nil, 0) == 0 else { return "unknown-boot" }
        return "\(time.tv_sec):\(time.tv_usec)"
    }
}
