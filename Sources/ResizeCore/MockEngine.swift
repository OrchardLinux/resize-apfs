import Foundation

/// Operates only on a JSON model. It never opens a disk or invokes storage tools.
/// The server drives tick independently of UI connections; tests inject time.
/// Mac-side only (mock server, tests): an actor, so it needs Swift concurrency.
@available(iOS 13, macOS 10.15, *)
public actor MockEngine {
    private struct Record: Codable {
        var layout: StorageLayout
        var operation: Operation?
        var scenario: MockScenario
        var timeScale: Double
        /// After a rename of the update snapshot: when the simulated restart ends.
        var restartAt: Date?
    }
    private var record: Record
    private var pendingPlans: [UUID: ResizePlan] = [:]
    private let stateURL: URL?
    private let workerPID: Int32

    public init(stateURL: URL? = nil, scenario: MockScenario = .normal,
                timeScale: Double = 1, workerPID: Int32 = 1) throws {
        self.stateURL = stateURL
        self.workerPID = workerPID
        if let stateURL, FileManager.default.fileExists(atPath: stateURL.path) {
            record = try JSONDecoder().decode(Record.self, from: Data(contentsOf: stateURL))
            if record.operation?.status == .running {
                record.operation?.status = .unknown
                record.operation?.workerPID = nil
                record.operation?.message = "The mock service restarted during an operation. Its previous worker no longer exists. No operation was retried."
                try Self.persist(record, to: stateURL)
            }
        } else {
            record = Record(layout: .fixture(scenario), operation: nil, scenario: scenario,
                            timeScale: max(0.01, timeScale))
            try Self.persist(record, to: stateURL)
        }
    }

    public func snapshot(at now: Date = Date(), allowOutage: Bool = true) throws -> ServiceSnapshot {
        if let restart = record.restartAt, now >= restart {
            // As after the device's restart: iOS runs from the live volume and orig-fs
            // is checkra1n's snapshot, which can be removed.
            let held = record.layout.systemSnapshot?.heldBytes
            record.layout.systemSnapshot = SystemSnapshot(present: true, removable: true, heldBytes: held)
            record.layout.snapshotVolumes = StorageLayout.mockSnapshotVolumes(orig: SnapshotVolume.Entry(name: SystemSnapshot.originalName, bootsFrom: false, revertsTo: false, heldBytes: held))
            record.layout.revision = UUID()
            record.restartAt = nil
            try save()
        }
        if allowOutage, record.scenario == .disconnect, let op = record.operation, op.isActive {
            let elapsed = now.timeIntervalSince(op.startedAt) / record.timeScale
            if elapsed >= 3 && elapsed < 9 { throw ResizeError("Simulated connection interruption. The independent worker continues.") }
        }
        return ServiceSnapshot(layout: record.layout, operation: record.operation,
                               scenario: record.scenario, capturedAt: now)
    }

    public func plan(_ request: PlanRequest) throws -> ResizePlan {
        try ensureIdle()
        if record.scenario == .noPrivileges { throw ResizeError("The privileged helper is unavailable. No storage changes were started.") }
        if record.scenario == .rejectedSizing { throw ResizeError("The resize service rejected this target size. No storage changes were started.") }
        let plan = try Planner.make(request, on: record.layout)
        if pendingPlans.count > 32 { pendingPlans.removeAll() }
        pendingPlans[plan.id] = plan
        return plan
    }

    public func start(_ request: StartRequest, at now: Date = Date()) throws -> ServiceSnapshot {
        if let op = record.operation, op.requestID == request.requestID {
            return try snapshot(at: now, allowOutage: false)
        }
        try ensureIdle()
        guard let plan = pendingPlans[request.planID] else { throw ResizeError("This review has expired. Review the operation again.") }
        guard plan.request.revision == record.layout.revision else { throw ResizeError("Storage changed after review. No operation was started.") }
        _ = try Planner.make(plan.request, on: record.layout)
        record.operation = Operation(id: UUID(), requestID: request.requestID, plan: plan, status: .running,
                                     stepIndex: 0, completedSteps: [], startedAt: now, stepStartedAt: now,
                                     lastConfirmedAt: now, observedCapacityBytes: record.layout.containerBytes,
                                     observedAt: now, workerPID: workerPID, message: nil)
        pendingPlans.removeAll()
        try save()
        return try snapshot(at: now, allowOutage: false)
    }

    /// As on the device: taken between two steps, ignored on the last one.
    public func stop(_ request: StopRequest, at now: Date = Date()) throws -> ServiceSnapshot {
        if let op = record.operation, op.id == request.operationID, op.canStop {
            record.operation?.stopRequested = true
            try save()
        }
        return try snapshot(at: now, allowOutage: false)
    }

    /// As on the device: kept with the finished operation.
    public func acknowledge(_ request: AcknowledgeRequest, at now: Date = Date()) throws -> ServiceSnapshot {
        if let op = record.operation, op.id == request.operationID, op.status == .completed || op.status == .stopped {
            record.operation?.acknowledged = true
            try save()
        }
        return try snapshot(at: now, allowOutage: false)
    }

    /// As on the device: refused while an operation is active, for a stale view,
    /// or for a snapshot iOS needs; afterwards the minimum is what the APFS
    /// query reports without it (here the iPod touch's 19.5 GB).
    public func removeSnapshot(_ request: SnapshotRequest, at now: Date = Date()) throws -> ServiceSnapshot {
        try ensureIdle()
        guard request.revision == record.layout.revision else { throw ResizeError("Storage changed. Inspect it again before removing the snapshot.") }
        guard let system = record.layout.systemSnapshot, system.present, system.name == request.name else {
            throw ResizeError("There is no snapshot \(request.name) to remove.")
        }
        guard system.removable else { throw ResizeError("iOS marked \(system.name) as the snapshot to revert to. It was not removed.") }
        // Without iOS's update snapshot, orig-fs is what can be taken again.
        record.layout.systemSnapshot = SystemSnapshot(name: system.isUpdate ? SystemSnapshot.originalName : system.name, present: false, removable: false)
        record.layout.snapshotVolumes = StorageLayout.mockSnapshotVolumes(orig: nil)
        record.layout.minimumContainerBytes = alignDown(19_500_000_000, to: record.layout.sectorSize)
        record.layout.revision = UUID()
        try save()
        return try snapshot(at: now, allowOutage: false)
    }

    /// As on the device: only the update snapshot iOS runs from, then a simulated restart.
    public func renameSnapshot(_ request: SnapshotRequest, at now: Date = Date()) throws -> ServiceSnapshot {
        try ensureIdle()
        guard request.revision == record.layout.revision else { throw ResizeError("Storage changed. Inspect it again; the snapshot was not renamed.") }
        guard let system = record.layout.systemSnapshot, system.renamable, system.name == request.name else {
            throw ResizeError("There is no snapshot \(request.name) that iOS runs from. Nothing was renamed.")
        }
        record.layout.systemSnapshot = SystemSnapshot(present: true, removable: false, heldBytes: system.heldBytes, restartPending: true)
        record.restartAt = now.addingTimeInterval(5 * record.timeScale)
        try save()
        return try snapshot(at: now, allowOutage: false)
    }

    public func takeSnapshot(_ request: SnapshotRequest, at now: Date = Date()) throws -> ServiceSnapshot {
        try ensureIdle()
        guard request.revision == record.layout.revision else { throw ResizeError("Storage changed. Inspect it again before taking a snapshot.") }
        guard let system = record.layout.systemSnapshot, !system.present, system.name == request.name else {
            throw ResizeError("A snapshot \(request.name) already exists or cannot be taken here.")
        }
        // A new snapshot references what is allocated now; the minimum stays.
        record.layout.systemSnapshot = SystemSnapshot(name: system.name, present: true, removable: true, heldBytes: 0)
        record.layout.snapshotVolumes = StorageLayout.mockSnapshotVolumes(orig: SnapshotVolume.Entry(name: system.name, bootsFrom: false, revertsTo: false, heldBytes: 0))
        record.layout.revision = UUID()
        try save()
        return try snapshot(at: now, allowOutage: false)
    }

    public func configure(_ request: ScenarioRequest, at now: Date = Date()) throws -> ServiceSnapshot {
        if record.operation?.isActive == true && !request.discardSimulation {
            throw ResizeError("An operation is active. Explicitly discard the simulation to reset it.")
        }
        guard request.timeScale.isFinite, request.timeScale >= 0.01, request.timeScale <= 100 else {
            throw ResizeError("Invalid mock time scale.")
        }
        record = Record(layout: .fixture(request.scenario), operation: nil,
                        scenario: request.scenario, timeScale: request.timeScale)
        pendingPlans.removeAll()
        try save()
        return try snapshot(at: now, allowOutage: false)
    }

    public func tick(at now: Date = Date()) throws {
        guard var op = record.operation, op.isActive, let step = op.currentStep else { return }
        // A shrink runs in steps sized from a spread-out space map, as on the device.
        if step == .shrinkAPFS && op.apfsStep == nil && op.stopRequested == true {
            op.endStopped(on: record.layout, steps: 0)
            record.operation = op
            try save()
            return
        }
        if step == .shrinkAPFS && op.apfsStep?.fromBytes != record.layout.containerBytes {
            let number = (op.apfsStep?.number ?? 0) + 1
            op.apfsStep = mockShrinkStep(number: number, previous: op.apfsStep == nil ? nil : 6, final: op.plan.targetBytes)
        }
        let duration: Double
        if step == .shrinkAPFS { duration = record.scenario == .longSilence ? 90 : 6 }
        else if step.isResize { duration = record.scenario == .longSilence ? 90 : 12 }
        else { duration = step == .verifyLayout ? 2 : 0.8 }
        op.lastConfirmedAt = now
        // Capacity is an observation, not interpolated progress. It stays unchanged
        // throughout relocation and changes only when the simulated resize commits.
        op.observedCapacityBytes = record.layout.containerBytes
        op.observedAt = now
        guard now.timeIntervalSince(op.stepStartedAt) >= duration * record.timeScale else {
            record.operation = op
            try save()
            return
        }
        if step.isResize && record.scenario == .workerCrash {
            op.status = .unknown; op.workerPID = nil
            op.message = "The resize worker disappeared. The outcome could not be established. No partition-table update was attempted."
        } else if step.isResize && record.scenario == .resizeError {
            op.status = .stopped; op.workerPID = nil
            op.message = "The simulated APFS resize call reported an error. Inspection confirms the original layout is unchanged."
        } else if [.shrinkPartition, .expandPartition].contains(step) && record.scenario == .partitionError {
            op.status = .stopped; op.workerPID = nil
            op.message = "The simulated partition-table update failed before writing. Verified APFS size: \(Capacity.gb(record.layout.containerBytes)); backing partition: \(Capacity.gb(record.layout.backingBytes))."
        } else if step == .verifyLayout && record.scenario == .verificationError {
            op.status = .unknown; op.workerPID = nil
            op.message = "Final storage verification could not establish a consistent result. Changes may have been applied. No automatic retry is available."
        } else {
            switch step {
            case .shrinkAPFS where (op.apfsStep?.targetBytes ?? op.plan.targetBytes) > op.plan.targetBytes:
                // An intermediate step: the next one starts on the following tick.
                record.layout.containerBytes = op.apfsStep!.targetBytes
                record.layout.revision = UUID()
                op.observedCapacityBytes = record.layout.containerBytes
                op.stepStartedAt = now
                if op.stopRequested == true { op.endStopped(on: record.layout, steps: op.apfsStep!.number) }
                record.operation = op
                try save()
                return
            case .shrinkAPFS, .growAPFS:
                record.layout.containerBytes = op.plan.targetBytes
                record.layout.revision = UUID()
                op.observedCapacityBytes = record.layout.containerBytes
            case .expandPartition, .shrinkPartition:
                // The GPT write that moves the boundary also removes the partitions
                // approved for erasing, as the device worker's does.
                if step == op.plan.removalStep { record.layout.partitions.removeAll { op.plan.request.replacing.contains($0.id) } }
                let index = record.layout.partitions.firstIndex { $0.id == record.layout.backingPartitionID }!
                record.layout.partitions[index].lastLBA = op.plan.after.apfs.lastLBA
                record.layout.revision = UUID()
            case .createLinux:
                let existing = Set(record.layout.partitions.map(\.id))
                record.layout.partitions += op.plan.after.partitions.filter { !existing.contains($0.id) }
                record.layout.revision = UUID()
            case .verifyAPFS:
                guard record.layout.containerBytes == op.plan.targetBytes else { throw ResizeError("Mock APFS verification failed.") }
            case .verifyLayout:
                try record.layout.validate()
                guard record.layout.containerBytes == op.plan.targetBytes,
                      record.layout.partitions == op.plan.after.partitions else { throw ResizeError("Mock layout verification failed.") }
            default: break
            }
            op.completedSteps.append(step)
            op.stepIndex += 1
            op.stepStartedAt = now
            if op.stepIndex == op.plan.steps.count {
                op.status = .completed; op.workerPID = nil
                op.message = "The requested simulated layout has been completed and verified."
            }
        }
        record.operation = op
        try save()
    }

    private func mockShrinkStep(number: Int, previous: Double?, final: Int64) -> APFSStepProgress {
        let current = record.layout.containerBytes
        let map = APFSSpaceMap.uniform(containerBytes: current, allocatedBytes: record.layout.allocatedBytes)
        let budget = ShrinkSteps.startingBudget
        let target = ShrinkSteps.nextTarget(from: current, to: final, map: map, budget: budget)
        return APFSStepProgress(number: number, plannedCount: number + ShrinkSteps.count(from: target, to: final, map: map, budget: budget),
                                fromBytes: current, targetBytes: target, dataBudgetBytes: budget, previousCallSeconds: previous)
    }

    private func ensureIdle() throws {
        guard record.operation?.status != .running, record.operation?.status != .unknown else {
            throw ResizeError("A previous operation is active or its outcome is unknown. No new operation was started.")
        }
    }
    private func save() throws { try Self.persist(record, to: stateURL) }
    private static func persist(_ record: Record, to url: URL?) throws {
        guard let url else { return }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let data = try JSONEncoder().encode(record)
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
