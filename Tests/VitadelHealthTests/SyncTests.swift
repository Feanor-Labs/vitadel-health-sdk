import HealthKit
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
        XCTAssertTrue(uploads.allSatisfy { $0.method == "POST" && $0.authorization == "Bearer access" })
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

    func testARefusedAccessTokenRefreshesOnceAndRetries() async throws {
        let rig = Rig()
        try rig.markSyncedOneDayAgo()
        rig.network.reset { request in
            switch (request.path, request.authorization) {
            case (Path.upload, "Bearer access"): return (401, Reply.error("access_token_revoked"))
            case (Path.refresh, nil):
                return (200, Reply.tokens(access: "access2", refresh: "refresh2", accessExpiresAt: Date(timeIntervalSince1970: 1_773_430_000)))
            case (Path.upload, "Bearer access2"): return (200, Reply.accepted)
            default: return (500, Data())
            }
        }

        let result = try await rig.engine.sync()

        XCTAssertEqual(result.uploads, 1)
        XCTAssertEqual(rig.callbackCalls.value, 0)
        let refresh = try XCTUnwrap(rig.network.requests.first { $0.path == Path.refresh })
        let body = jsonObject(refresh.body)
        XCTAssertEqual(body["refreshToken"] as? String, "refresh")
        XCTAssertEqual(body["accessTtlMinutes"] as? Int, 1_440)
        XCTAssertEqual(body["refreshTtlDays"] as? Int, 180)
        XCTAssertEqual(rig.tokenStore.load()?.refreshToken, "refresh2")
    }

    func testASecondRefusalAfterTheRefreshEndsTheSyncWithoutLooping() async throws {
        let rig = Rig()
        try rig.markSyncedOneDayAgo()
        rig.network.reset { request in
            request.path == Path.refresh
                ? (200, Reply.tokens(access: "access2", refresh: "refresh2", accessExpiresAt: Date(timeIntervalSince1970: 1_773_430_000)))
                : (401, Reply.error("invalid_access_token"))
        }
        await assertSyncThrows(rig, .tokenExpired)
        XCTAssertEqual(rig.network.requests.filter { $0.path == Path.refresh }.count, 1)
        XCTAssertEqual(rig.uploads().count, 2)
    }

    func testALostSessionAsksTheAppForANewTokenAndContinues() async throws {
        let rig = Rig()
        try rig.markSyncedOneDayAgo()
        rig.replacement.value = "minted-again"
        rig.network.reset { request in
            switch (request.path, request.authorization) {
            case (Path.upload, "Bearer access"): return (401, Reply.error("access_token_expired"))
            case (Path.refresh, nil):
                if jsonObject(request.body)["refreshToken"] as? String == "refresh" { return (401, Reply.error("invalid_refresh_token")) }
                return (200, Reply.tokens(access: "access3", refresh: "refresh3", accessExpiresAt: Date(timeIntervalSince1970: 1_773_430_000)))
            case (Path.upload, "Bearer access3"): return (200, Reply.accepted)
            default: return (500, Data())
            }
        }

        let result = try await rig.engine.sync()

        XCTAssertEqual(result.uploads, 1)
        XCTAssertEqual(rig.callbackCalls.value, 1)
        XCTAssertEqual(rig.tokenStore.load()?.refreshToken, "refresh3")
    }

    func testWithoutANewTokenTheSyncThrowsTokenExpiredAndKeepsTheData() async throws {
        let rig = Rig()
        try rig.markSyncedOneDayAgo()
        rig.replacement.value = nil
        rig.network.reset { request in
            request.path == Path.refresh ? (401, Reply.error("refresh_token_expired")) : (401, Reply.error("access_token_expired"))
        }

        await assertSyncThrows(rig, .tokenExpired)

        XCTAssertEqual(rig.callbackCalls.value, 1)
        XCTAssertEqual(rig.queue.count, 1)
        XCTAssertEqual(rig.tokenStore.load()?.refreshToken, "refresh") // the app may supply a new token later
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

    // MARK: - The queue stays bounded

    func testTenRefusedSyncsLeaveOneReadsRequestsAndTheNextGoodSyncSendsEveryDayOnce() async throws {
        let rig = Rig(token: Rig.session(accessLeft: 40 * 86_400))
        try rig.markSyncedOneDayAgo()
        rig.network.reset { _ in (503, Reply.error("overloaded")) }

        for day in 1...10 {
            _ = try? await rig.engine.sync()
            XCTAssertEqual(rig.queue.count, 1, "after offline day \(day)")
            rig.clock.value += 86_400
        }

        rig.network.reset(ok())
        let result = try await rig.engine.sync()

        let dates = try rig.uploads().flatMap { try rig.rows(in: $0).compactMap { $0["dateLocal"] as? String } }
        XCTAssertEqual(dates.count, Set(dates).count)
        XCTAssertEqual(dates.min(), "2026-03-09") // the oldest day of the first read that never went out
        XCTAssertEqual(dates.max(), "2026-03-22")
        XCTAssertEqual(dates.count, 14)
        XCTAssertEqual(result.pendingUploads, 0)
    }

    func testAWaitingRequestPullsTheReadBackToItsOldestDayButNeverPastNinety() {
        let queue = UploadQueue(directory: makeTemporaryDirectory())
        let la = TestCalendar.losAngeles
        let now = la.moment(2026, 3, 12, 15)
        XCTAssertEqual(SyncEngine.daysBack(toReach: [], now: now, calendar: la), 0)
        try? queue.enqueue(Data(), windowKey: "2026-03-02-to-2026-03-05")
        try? queue.enqueue(Data(), windowKey: "2025-01-01-to-2025-01-31")
        XCTAssertEqual(SyncEngine.daysBack(toReach: Array(queue.entries().prefix(1)), now: now, calendar: la), 10)
        XCTAssertEqual(SyncEngine.daysBack(toReach: queue.entries(), now: now, calendar: la), 90)
    }

    // MARK: - Workouts

    func testWorkoutsRideInTheRequestOfTheDayTheyStartIn() async throws {
        let rig = Rig()
        let la = TestCalendar.losAngeles
        let start = la.moment(2026, 1, 31, 7)   // 40 days before March 12
        rig.source.workoutSamples = [
            WorkoutSample(
                id: "W-1", type: "running", start: start, end: start.addingTimeInterval(3_300),
                duration: 3_000, distanceMeters: 8_000, activeEnergyKcal: 520.4,
                averageHeartRate: 151.4, maximumHeartRate: 178, isIndoor: false, timeZoneIdentifier: nil
            ),
        ]
        rig.network.reset(ok())

        let result = try await rig.engine.sync()

        XCTAssertEqual(result.workouts, 1)
        let carrying = try rig.uploads().filter { upload in
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: upload.body) as? [String: Any])
            return !((object["workouts"] as? [Any]) ?? []).isEmpty
        }
        XCTAssertEqual(carrying.count, 1)
        let rows = try rig.rows(in: carrying[0]).compactMap { $0["dateLocal"] as? String }
        XCTAssertTrue(rows.contains("2026-01-31"))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: carrying[0].body) as? [String: Any])
        let workout = try XCTUnwrap((object["workouts"] as? [[String: Any]])?.first)
        XCTAssertEqual(workout["activityId"] as? String, "W-1")
        XCTAssertEqual(workout["type"] as? String, "running")
        XCTAssertEqual(workout["timezone"] as? String, "America/Los_Angeles")
        XCTAssertEqual(workout["durationSec"] as? Int, 3_000)
        XCTAssertEqual(workout["elapsedTimeSec"] as? Int, 3_300)
        XCTAssertEqual(workout["avgHr"] as? Int, 151)
        XCTAssertEqual(workout["maxHr"] as? Int, 178)
        XCTAssertEqual(workout["calories"] as? Double, 520.4)
        XCTAssertEqual(workout["isIndoor"] as? Bool, false)
        XCTAssertEqual(workout["startTimeUtc"] as? String, "2026-01-31T15:00:00.000Z")
    }

    func testAWorkoutOnlyDayStillGoesOutAndMissingMeasuresStayOut() async throws {
        let rig = Rig()
        rig.source.fillEveryDay = [:]
        let start = TestCalendar.losAngeles.moment(2026, 3, 11, 18)
        rig.source.workoutSamples = [
            WorkoutSample(
                id: "W-2", type: "other", start: start, end: start.addingTimeInterval(1_800),
                duration: 1_700, distanceMeters: 0, activeEnergyKcal: nil,
                averageHeartRate: nil, maximumHeartRate: nil, isIndoor: nil, timeZoneIdentifier: "Europe/Berlin"
            ),
        ]
        try rig.markSyncedOneDayAgo()
        rig.network.reset(ok())
        _ = try await rig.engine.sync()
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(rig.uploads().first).body) as? [String: Any])
        let workout = try XCTUnwrap((object["workouts"] as? [[String: Any]])?.first)
        XCTAssertEqual(Set(workout.keys), ["activityId", "type", "startTimeUtc", "timezone", "durationSec", "elapsedTimeSec"])
        XCTAssertEqual(workout["timezone"] as? String, "Europe/Berlin")
    }

    func testActivityTypesMapToTheUploadsNames() {
        XCTAssertEqual(HealthKitDataSource.workoutType(for: .running), "running")
        XCTAssertEqual(HealthKitDataSource.workoutType(for: .functionalStrengthTraining), "strength")
        XCTAssertEqual(HealthKitDataSource.workoutType(for: .highIntensityIntervalTraining), "hiit")
        XCTAssertEqual(HealthKitDataSource.workoutType(for: .tennis), "other")
    }
}
