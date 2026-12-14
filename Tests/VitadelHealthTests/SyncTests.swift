import XCTest
@testable import VitadelHealth

/// The sync, the queue and the errors a developer meets, against a stub that follows the contract.
final class SyncTests: XCTestCase {
    private func ok() -> @Sendable (StubNetwork.Recorded) throws -> (Int, Data) {
        { _ in (200, Reply.accepted) }
    }

    // MARK: - What goes out

    func testFirstSyncBackfillsNinetyDaysInThreeRequestsOldestFirst() async throws {
        let rig = Rig()
        rig.network.reset(ok())

        let result = try await rig.engine.sync()

        let uploads = rig.uploads()
        XCTAssertEqual(uploads.count, 3)
        XCTAssertTrue(uploads.allSatisfy { $0.method == "POST" && $0.authorization == "Bearer tok" })
        let sizes = try uploads.map { try rig.rows(in: $0).count }
        XCTAssertEqual(sizes, [29, 31, 31])
        let dates = try uploads.flatMap { try rig.rows(in: $0).compactMap { $0["dateLocal"] as? String } }
        XCTAssertEqual(Set(dates).count, 91)
        XCTAssertEqual(try rig.rows(in: uploads[0]).last?["dateLocal"] as? String, "2025-12-12") // 90 days before March 12
        XCTAssertEqual(result.days, 91)
        XCTAssertEqual(result.uploads, 3)
        XCTAssertEqual(result.pendingUploads, 0)
        XCTAssertNotNil(rig.state.state.lastUploadAt)

        // The next sync reads the last three days and the day before: one request.
        rig.network.reset(ok())
        rig.clock.value += 3600
        let next = try await rig.engine.sync()
        XCTAssertEqual(rig.uploads().count, 1)
        XCTAssertEqual(next.days, 4)
    }

    func testAChangeInHealthWidensTheNextRead() async throws {
        let rig = Rig()
        try rig.markSyncedOneDayAgo()
        rig.source.changes[.steps] = TestCalendar.losAngeles.moment(2026, 3, 2, 15)
        rig.network.reset(ok())

        let result = try await rig.engine.sync()

        XCTAssertEqual(result.days, 13) // ten days back, two days of overlap, and today
        XCTAssertNil(rig.state.state.pendingChange)
    }

    // MARK: - The queue

    func testNoNetworkKeepsTheUploadAndTheNextSyncSendsItOnce() async throws {
        let rig = Rig()
        try rig.markSyncedOneDayAgo()
        rig.network.reset { _ in throw urlError(.notConnectedToInternet) }

        do {
            _ = try await rig.engine.sync()
            XCTFail("expected noNetwork")
        } catch {
            XCTAssertEqual(error as? VitadelHealthError, .noNetwork)
        }
        XCTAssertEqual(rig.queue.count, 1)
        // A second offline sync replaces the waiting request for the same days. It does not add one.
        _ = try? await rig.engine.sync()
        XCTAssertEqual(rig.queue.count, 1)

        let firstAttempt = try XCTUnwrap(rig.uploads().first).body
        rig.network.reset(ok())
        let result = try await rig.engine.sync()

        XCTAssertEqual(rig.uploads().count, 1)
        XCTAssertEqual(rig.uploads().first?.body, firstAttempt) // the same bytes: the server upserts the same ids
        XCTAssertEqual(rig.queue.count, 0)
        XCTAssertEqual(result.uploads, 1)
    }

    func testTheQueueSurvivesTheAppBeingKilled() async throws {
        let first = Rig()
        try first.markSyncedOneDayAgo()
        first.network.reset { _ in throw urlError(.networkConnectionLost) }
        _ = try? await first.engine.sync()
        XCTAssertEqual(first.queue.count, 1)

        // A new process: new objects, same folder.
        let second = Rig(root: first.root)
        XCTAssertEqual(second.queue.count, 1)
        XCTAssertNotNil(second.state.state.syncedThrough)
        second.source.fillEveryDay = [:]
        second.network.reset(ok())
        let result = try await second.engine.sync()
        XCTAssertEqual(result.uploads, 1)
        XCTAssertEqual(second.queue.count, 0)
    }

    func testAFullPlanKeepsTheDataAndSaysSo() async throws {
        let rig = Rig()
        try rig.markSyncedOneDayAgo()
        rig.network.reset { _ in (402, Reply.error("plan_full")) }
        do {
            _ = try await rig.engine.sync()
            XCTFail("expected planFull")
        } catch {
            XCTAssertEqual(error as? VitadelHealthError, .planFull)
        }
        XCTAssertEqual(rig.queue.count, 1)
    }

    func testServerErrorsCarryTheStatusAndCode() async throws {
        let rig = Rig()
        try rig.markSyncedOneDayAgo()
        rig.network.reset { _ in (503, Reply.error("overloaded")) }
        do {
            _ = try await rig.engine.sync()
            XCTFail("expected serverRefused")
        } catch {
            XCTAssertEqual(error as? VitadelHealthError, .serverRefused(status: 503, code: "overloaded"))
        }
        XCTAssertEqual(rig.queue.count, 1) // a fault may pass: keep it

        rig.network.reset { _ in (422, Reply.error("invalid_payload")) }
        do {
            _ = try await rig.engine.sync()
            XCTFail("expected serverRefused")
        } catch {
            XCTAssertEqual(error as? VitadelHealthError, .serverRefused(status: 422, code: "invalid_payload"))
        }
        XCTAssertEqual(rig.queue.count, 0) // refused for good: sending it again cannot work
        XCTAssertEqual(rig.uploads().count, 1)
    }

    // MARK: - Refusals before any read

    func testSyncNamesWhatIsMissing() async throws {
        let notConnected = Rig(token: nil)
        await assertSyncThrows(notConnected, .notConnected)

        let noHealth = Rig()
        noHealth.source.isAvailable = false
        await assertSyncThrows(noHealth, .healthDataUnavailable)

        let notAsked = Rig()
        notAsked.network.reset(nil)
        notAsked.source.needsAuthorization = true
        await assertSyncThrows(notAsked, .accessNotRequested)
        XCTAssertTrue(notAsked.network.requests.isEmpty)
    }

    private func assertSyncThrows(_ rig: Rig, _ expected: VitadelHealthError, line: UInt = #line) async {
        do {
            _ = try await rig.engine.sync()
            XCTFail("expected \(expected)", line: line)
        } catch {
            XCTAssertEqual(error as? VitadelHealthError, expected, line: line)
        }
    }

    // MARK: - Tokens inside a sync

    func testARefusedTokenAsksTheAppForANewOneAndRetries() async throws {
        let rig = Rig()
        try rig.markSyncedOneDayAgo()
        rig.replacement.value = "fresh"
        rig.network.reset { request in
            switch (request.path, request.authorization) {
            case ("/api/v1/sdk/apple-health", "Bearer tok"): return (401, Reply.error("token_revoked"))
            case ("/api/v1/sdk/token/refresh", "Bearer fresh"):
                return (200, Reply.token("fresh2", expiresAt: Date(timeIntervalSince1970: 1_800_000_000)))
            case ("/api/v1/sdk/apple-health", "Bearer fresh2"): return (200, Reply.accepted)
            default: return (500, Data())
            }
        }

        let result = try await rig.engine.sync()

        XCTAssertEqual(result.uploads, 1)
        XCTAssertEqual(rig.callbackCalls.value, 1)
        XCTAssertEqual(rig.tokenStore.load()?.token, "fresh2")
    }

    func testWithoutANewTokenTheSyncThrowsTokenExpiredAndKeepsTheData() async throws {
        let rig = Rig()
        try rig.markSyncedOneDayAgo()
        rig.replacement.value = nil
        rig.network.reset { _ in (401, Reply.error("token_expired")) }

        await assertSyncThrows(rig, .tokenExpired)

        XCTAssertEqual(rig.callbackCalls.value, 1)
        XCTAssertEqual(rig.queue.count, 1)
        XCTAssertEqual(rig.tokenStore.load()?.token, "tok") // still stored: the app may supply a new one later
    }

    // MARK: - State and queue

    func testQueueSendsInTheOrderItWasFilledAndReplacesTheSameWindow() throws {
        let queue = UploadQueue(directory: makeTemporaryDirectory())
        try queue.enqueue(Data("a".utf8), windowKey: "2026-03-01-to-2026-03-05")
        try queue.enqueue(Data("b".utf8), windowKey: "2026-03-06-to-2026-03-10")
        try queue.enqueue(Data("a2".utf8), windowKey: "2026-03-01-to-2026-03-05")

        let bodies = try queue.entries().map { String(decoding: try $0.body(), as: UTF8.self) }
        XCTAssertEqual(bodies, ["b", "a2"])
        queue.purge()
        XCTAssertEqual(queue.count, 0)
    }

    func testANewerHealthChangeSurvivesAnOlderSyncsClear() throws {
        let store = StateStore(directory: makeTemporaryDirectory())
        let early = Date(timeIntervalSince1970: 1_786_586_400)
        let first = try store.mergePendingChange(earliestChangedAt: early)
        let newer = try store.mergePendingChange(earliestChangedAt: early - 3600)

        try store.clearPendingChange(first)
        XCTAssertEqual(store.state.pendingChange, newer)
        XCTAssertEqual(newer.earliestChangedAt, early - 3600)
        try store.clearPendingChange(newer)
        XCTAssertNil(store.state.pendingChange)
    }

    func testStateSurvivesANewStoreOnTheSameFolder() throws {
        let directory = makeTemporaryDirectory()
        let first = StateStore(directory: directory)
        let date = Date(timeIntervalSince1970: 1_786_586_400)
        try first.update { $0.lastUploadAt = date; $0.kinds = [.steps, .sleep] }
        let second = StateStore(directory: directory)
        XCTAssertEqual(second.state.lastUploadAt, date)
        XCTAssertEqual(second.state.kinds, [.steps, .sleep])
        second.purge()
        XCTAssertNil(StateStore(directory: directory).state.lastUploadAt)
    }
}
