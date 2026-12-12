import XCTest
@testable import ResizeCore

final class QuietGateTests: XCTestCase {
    /// A simulated clock: `sleep` advances it, `writes` says at which seconds
    /// iOS wrote (the sample changes then).
    private final class Clock {
        var time: Double = 0
        var bootAge: Double
        var writes: Set<Int>
        var written: UInt64 = 0
        var ticks = 0
        init(bootAge: Double, writes: Set<Int> = []) { self.bootAge = bootAge; self.writes = writes }
        func run(cancelAt: Double? = nil) -> QuietGate.Outcome {
            QuietGate.wait(uptime: { self.bootAge + self.time },
                           now: { self.time },
                           sample: {
                               if self.writes.contains(Int(self.time)) { self.written += 4096 }
                               return DiskActivity(writeBytes: self.written, writeOperations: self.written / 4096, freeBlocks: 1000)
                           },
                           sleep: { self.time += $0 },
                           cancelled: { cancelAt.map { self.time >= $0 } ?? false },
                           tick: { self.ticks += 1 })
        }
    }

    func testAQuietDiskLongAfterBootWaitsTheQuietTimeOnly() {
        let clock = Clock(bootAge: 600)
        XCTAssertEqual(clock.run(), .quiet(waited: QuietGate.quietSeconds))
        XCTAssertGreaterThan(clock.ticks, 0, "the engine confirms its operation while it waits")
    }

    func testEarlyAfterBootItWaitsForTheMinimumUptime() {
        // ricktav's J81 panicked 17 to 35 s after boot: no call before three minutes.
        let clock = Clock(bootAge: 20)
        XCTAssertEqual(clock.run(), .quiet(waited: QuietGate.minimumUptime - 20))
    }

    func testEveryWriteRestartsTheQuietTime() {
        let clock = Clock(bootAge: 600, writes: [10, 30])
        XCTAssertEqual(clock.run(), .quiet(waited: 30 + QuietGate.quietSeconds))
    }

    func testAChangeInFreeSpaceAloneCountsAsAWrite() {
        var time: Double = 0
        let outcome = QuietGate.wait(uptime: { 600 + time }, now: { time },
                                     sample: { DiskActivity(writeBytes: nil, writeOperations: nil, freeBlocks: time < 20 ? 1000 : 999) },
                                     sleep: { time += $0 })
        XCTAssertEqual(outcome, .quiet(waited: 20 + QuietGate.quietSeconds))
    }

    func testADiskThatNeverGoesQuietIsWaitedForAtMostTheLimit() {
        let clock = Clock(bootAge: 600, writes: Set(stride(from: 0, to: 2000, by: 20)))
        XCTAssertEqual(clock.run(), .timedOut(waited: QuietGate.maximumWait))
    }

    func testAStopEndsTheWait() {
        let clock = Clock(bootAge: 20)
        XCTAssertEqual(clock.run(cancelAt: 5), .cancelled(waited: 5))
    }

    func testWithoutCountersItStillWaitsTheQuietTimeAfterTheMinimumUptime() {
        var time: Double = 0
        let outcome = QuietGate.wait(uptime: { 100 + time }, now: { time },
                                     sample: { DiskActivity(writeBytes: nil, writeOperations: nil, freeBlocks: nil) },
                                     sleep: { time += $0 })
        XCTAssertEqual(outcome, .quiet(waited: QuietGate.minimumUptime - 100))
    }
}
