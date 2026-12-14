import XCTest
@testable import VitadelHealth

/// The server reads the upload with the code it runs for the Vitadel iPhone app, so the JSON
/// must carry the same keys and types. The fixture is the server's type block, copied.
final class ContractTests: XCTestCase {
    private struct Contract: Decodable {
        let body: [String: String]
        let dailyMetrics: [String: String]
        let dailyMetricsRequired: [String]
        let dailyMetricsNeverSent: [String]
        let sleepSessions: [String: String]
        let sleepSessionsRequired: [String]
        let workouts: [String: String]
        let workoutsRequired: [String]
    }

    private func loadContract() throws -> Contract {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "server-contract", withExtension: "json", subdirectory: "Fixtures"))
        return try JSONDecoder().decode(Contract.self, from: Data(contentsOf: url))
    }

    private func fullRow() -> DailyMetricsUpload {
        var row = DailyMetricsUpload(dateLocal: "2026-03-10", timezone: "America/Los_Angeles")
        row.sleepDurationMin = 450
        row.deepSleepMin = 80
        row.remSleepMin = 100
        row.coreSleepMin = 270
        row.sleepEfficiency = 92.5
        row.steps = 8_000
        row.activeEnergyKcal = 410.5
        row.exerciseMinutes = 32
        row.hrvRmssd = 61.5
        row.hrvSampleCount = 4
        row.hrvDistinctHourCount = 3
        row.hrvWindowStartUtc = "2026-03-10T05:00:00.000Z"
        row.hrvWindowEndUtc = "2026-03-10T15:00:00.000Z"
        row.hrvSampleStartUtc = "2026-03-10T07:00:00.000Z"
        row.hrvSampleEndUtc = "2026-03-10T12:00:00.000Z"
        row.hrvAggregationMethod = "median"
        row.hrvMeasurementStatistic = "SDNN"
        row.hrvProviderMetric = "heartRateVariabilitySDNN"
        row.hrvRecoveryQualified = true
        row.hrvSourceNames = ["Apple Watch"]
        row.rhrBpm = 54
        row.vo2Max = 48.2
        row.respiratoryRate = 14.2
        row.bloodOxygenPct = 97
        row.wristTemperatureC = 35.1
        row.weightKg = 70.4
        row.bodyFatPct = 18.5
        return row
    }

    private func fullSession() -> SleepSessionUpload {
        SleepSessionUpload(
            sessionId: "apple-health-sleep-2026-03-10-2026-03-10T06:00:00.000Z",
            dateLocal: "2026-03-10",
            timezone: "America/Los_Angeles",
            startTimeUtc: "2026-03-10T06:00:00.000Z",
            endTimeUtc: "2026-03-10T14:00:00.000Z",
            durationSec: 28_800, asleepDurationSec: 27_000,
            deepSleepSec: 4_800, remSleepSec: 6_000, coreSleepSec: 16_200, awakeSec: 1_800,
            efficiency: 93.75, isNap: false
        )
    }

    private func jsonType(_ value: Any) -> String {
        if value is [Any] {
            let items = value as! [Any]
            return items.allSatisfy { $0 is String } && !items.isEmpty ? "string[]" : "array"
        }
        if value is String { return "string" }
        if let number = value as? NSNumber {
            return CFGetTypeID(number) == CFBooleanGetTypeID() ? "boolean" : "number"
        }
        return "other"
    }

    private func assertMatches(_ object: [String: Any], _ allowed: [String: String], file: StaticString = #filePath, line: UInt = #line) {
        for (key, value) in object {
            XCTAssertEqual(allowed[key], jsonType(value), "key \(key)", file: file, line: line)
        }
    }

    private func fullWorkout() -> WorkoutUpload {
        WorkoutUpload(
            activityId: "8C0E3B6A-0000-4000-8000-000000000001", type: "running",
            startTimeUtc: "2026-03-10T15:00:00.000Z", timezone: "America/Los_Angeles",
            durationSec: 3_000, elapsedTimeSec: 3_300, distanceM: 8_000.5, calories: 520.4,
            avgHr: 151, maxHr: 178, isIndoor: false
        )
    }

    func testWorkoutKeysAndTypesMatchTheServerContract() throws {
        let contract = try loadContract()
        let body = UploadBody(workouts: [fullWorkout()], dailyMetrics: [], sleepSessions: [])
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body.encoded()) as? [String: Any])
        let workout = try XCTUnwrap((object["workouts"] as? [[String: Any]])?.first)
        assertMatches(workout, contract.workouts)
        XCTAssertEqual(Set(workout.keys), Set(contract.workouts.keys))
        XCTAssertTrue(Set(contract.workoutsRequired).isSubset(of: workout.keys))
        // Health UUIDs are the workout's id.
        XCTAssertNotNil(UUID(uuidString: try XCTUnwrap(workout["activityId"] as? String)))
        XCTAssertFalse(body.isEmpty)
    }

    func testBodyKeysAndTypesMatchTheServerContract() throws {
        let contract = try loadContract()
        let body = UploadBody(dailyMetrics: [fullRow()], sleepSessions: [fullSession()])
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body.encoded()) as? [String: Any])

        XCTAssertEqual(Set(object.keys), Set(contract.body.keys))
        assertMatches(object, contract.body)

        let row = try XCTUnwrap((object["dailyMetrics"] as? [[String: Any]])?.first)
        assertMatches(row, contract.dailyMetrics)
        // Every key the server reads is sent, except the one score the iPhone app leaves to the server.
        XCTAssertEqual(
            Set(contract.dailyMetrics.keys).subtracting(row.keys),
            Set(contract.dailyMetricsNeverSent)
        )
        XCTAssertTrue(Set(contract.dailyMetricsRequired).isSubset(of: row.keys))

        let session = try XCTUnwrap((object["sleepSessions"] as? [[String: Any]])?.first)
        assertMatches(session, contract.sleepSessions)
        XCTAssertEqual(Set(session.keys), Set(contract.sleepSessions.keys))
        XCTAssertTrue(Set(contract.sleepSessionsRequired).isSubset(of: session.keys))
    }

    func testEmptyFieldsAreLeftOutOfTheJSON() throws {
        var row = DailyMetricsUpload(dateLocal: "2026-03-10", timezone: "UTC")
        row.steps = 100
        let body = UploadBody(dailyMetrics: [row], sleepSessions: [])
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body.encoded()) as? [String: Any])
        let sent = try XCTUnwrap((object["dailyMetrics"] as? [[String: Any]])?.first)
        XCTAssertEqual(Set(sent.keys), ["dateLocal", "timezone", "steps"])
        XCTAssertEqual((object["workouts"] as? [Any])?.count, 0)
    }

    func testTimesUseTheIPhoneAppFormat() {
        let date = Date(timeIntervalSince1970: 1_773_122_400.5)
        XCTAssertEqual(date.vitadelISO8601, "2026-03-10T06:00:00.500Z")
    }

    func testIdenticalDataEncodesToIdenticalBytes() throws {
        let body = UploadBody(dailyMetrics: [fullRow()], sleepSessions: [fullSession()])
        XCTAssertEqual(try body.encoded(), try body.encoded())
    }
}
