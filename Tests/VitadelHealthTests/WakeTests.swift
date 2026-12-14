import XCTest
@testable import VitadelHealth

/// A Health wake holds its completion handler until the sync ends, with a cap, once, and one sync per burst.
final class WakeTests: XCTestCase {
    private actor FakeEngine: WakeEngine {
        var syncCalls = 0
        var syncFinished = 0
        var changes = 0
        let syncTime: UInt64
        let fails: Bool

        init(syncTime: UInt64, fails: Bool = false) {
            self.syncTime = syncTime
            self.fails = fails
        }

        func recordChange(for type: ObservedType) async { changes += 1 }

        func sync() async throws -> SyncResult {
            syncCalls += 1
            try? await Task.sleep(nanoseconds: syncTime)
            syncFinished += 1
            if fails { throw VitadelHealthError.planFull }
            return SyncResult(days: 1, sleepSessions: 0, workouts: 0, uploads: 1, pendingUploads: 0)
        }

        nonisolated var hasWork: Bool { false }

        var snapshot: (calls: Int, finished: Int) { (syncCalls, syncFinished) }
    }

    private final class Handlers: @unchecked Sendable {
        private let lock = NSLock()
        private var counts: [Int: Int] = [:]
        func handler(_ id: Int) -> @Sendable () -> Void {
            { self.lock.withLock { self.counts[id, default: 0] += 1 } }
        }
        func count(_ id: Int) -> Int { lock.withLock { counts[id, default: 0] } }
        var total: Int { lock.withLock { counts.values.reduce(0, +) } }
    }

    private func ms(_ value: UInt64) -> UInt64 { value * 1_000_000 }
    private func wait(_ milliseconds: UInt64) async { try? await Task.sleep(nanoseconds: ms(milliseconds)) }

    func testHandlersAreHeldUntilTheSyncEnds() async {
        let engine = FakeEngine(syncTime: ms(300))
        let coordinator = WakeCoordinator(engine: engine, burstWindow: ms(30), releaseCap: ms(5_000), retryDelay: ms(5_000))
        let handlers = Handlers()

        await coordinator.wake(for: .steps, done: handlers.handler(1))

        await wait(200) // inside the burst window and the sync
        XCTAssertEqual(handlers.count(1), 0)
        await wait(400)
        XCTAssertEqual(handlers.count(1), 1)
        let snapshot = await engine.snapshot
        XCTAssertEqual(snapshot.finished, 1)
    }

    func testASlowSyncReleasesItsHandlersAtTheCap() async {
        let engine = FakeEngine(syncTime: ms(1_500))
        let coordinator = WakeCoordinator(engine: engine, burstWindow: ms(20), releaseCap: ms(250), retryDelay: ms(5_000))
        let handlers = Handlers()

        await coordinator.wake(for: .sleep, done: handlers.handler(1))

        await wait(600)
        XCTAssertEqual(handlers.count(1), 1)
        let midway = await engine.snapshot
        XCTAssertEqual(midway.finished, 0) // the sync is still running
        await wait(1_400)
        XCTAssertEqual(handlers.count(1), 1) // and does not call the handler again
    }

    func testABurstRunsOneSyncAndEveryHandlerRunsOnce() async {
        let engine = FakeEngine(syncTime: ms(100))
        let coordinator = WakeCoordinator(engine: engine, burstWindow: ms(200), releaseCap: ms(5_000), retryDelay: ms(5_000))
        let handlers = Handlers()

        await coordinator.wake(for: .sleep, done: handlers.handler(1))
        await wait(40)
        await coordinator.wake(for: .heartRateVariability, done: handlers.handler(2))
        await wait(40)
        await coordinator.wake(for: .steps, done: handlers.handler(3))

        await wait(700)
        let snapshot = await engine.snapshot
        XCTAssertEqual(snapshot.calls, 1)
        XCTAssertEqual([handlers.count(1), handlers.count(2), handlers.count(3)], [1, 1, 1])
        let changes = await engine.changes
        XCTAssertEqual(changes, 3)
    }

    func testAFailedSyncStillReleasesTheHandlerOnce() async {
        let engine = FakeEngine(syncTime: ms(20), fails: true)
        let coordinator = WakeCoordinator(engine: engine, burstWindow: ms(20), releaseCap: ms(5_000), retryDelay: ms(5_000))
        let handlers = Handlers()
        await coordinator.wake(for: .steps, done: handlers.handler(1))
        await wait(300)
        XCTAssertEqual(handlers.count(1), 1)
    }

    func testStoppingReleasesWaitingHandlers() async {
        let engine = FakeEngine(syncTime: ms(20))
        let coordinator = WakeCoordinator(engine: engine, burstWindow: ms(5_000), releaseCap: ms(5_000), retryDelay: ms(5_000))
        let handlers = Handlers()
        await coordinator.wake(for: .steps, done: handlers.handler(1))
        await coordinator.stop()
        XCTAssertEqual(handlers.count(1), 1)
    }

    func testOnlyNetworkAndServerFaultsAreWorthRetrying() {
        XCTAssertTrue(WakeCoordinator.worthRetrying(.noNetwork))
        XCTAssertTrue(WakeCoordinator.worthRetrying(.serverRefused(status: 503, code: nil)))
        XCTAssertTrue(WakeCoordinator.worthRetrying(.serverRefused(status: 429, code: "rate_limited")))
        XCTAssertFalse(WakeCoordinator.worthRetrying(.serverRefused(status: 422, code: nil)))
        XCTAssertFalse(WakeCoordinator.worthRetrying(.planFull))
        XCTAssertFalse(WakeCoordinator.worthRetrying(.tokenExpired))
        XCTAssertFalse(WakeCoordinator.worthRetrying(.accessNotRequested))
    }
}
