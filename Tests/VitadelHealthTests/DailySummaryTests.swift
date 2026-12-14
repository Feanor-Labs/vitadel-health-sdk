import XCTest
@testable import VitadelHealth

/// What a day of Health data becomes: the night, the heart signals, the totals, the vitals.
final class DailySummaryTests: XCTestCase {
    private let la = TestCalendar.losAngeles
    private let log: @Sendable (String) -> Void = { _ in }

    private func builder(
        _ source: FakeHealthSource,
        calendar: Calendar? = nil,
        kinds: Set<HealthDataKind> = .all
    ) -> DailySummaryBuilder {
        source.calendar = calendar ?? la
        return DailySummaryBuilder(source: source, calendar: calendar ?? la, kinds: kinds, log: log)
    }

    private func segment(_ stage: SleepStage, _ start: Date, _ end: Date) -> SleepSegment {
        SleepSegment(stage: stage, interval: DateInterval(start: start, end: end))
    }

    /// 11 pm March 11 to 7 am March 12 in Los Angeles, as one stretch of core sleep.
    private func ordinaryNight() -> [SleepSegment] {
        [segment(.core, la.moment(2026, 3, 11, 23), la.moment(2026, 3, 12, 7))]
    }

    // MARK: - Sleep

    func testSleepSummaryMergesSourcesAndClipsToTheNightWindow() async throws {
        let source = FakeHealthSource()
        source.sleep = [
            // Two sources record the same core sleep and overlap from 1 am to 3 am.
            segment(.core, la.moment(2026, 3, 11, 23), la.moment(2026, 3, 12, 3)),
            segment(.core, la.moment(2026, 3, 12, 1), la.moment(2026, 3, 12, 5)),
            segment(.deep, la.moment(2026, 3, 12, 5), la.moment(2026, 3, 12, 6)),
            segment(.rem, la.moment(2026, 3, 12, 6), la.moment(2026, 3, 12, 7)),
            segment(.awake, la.moment(2026, 3, 12, 7), la.moment(2026, 3, 12, 7, 20)),
            segment(.inBed, la.moment(2026, 3, 11, 22, 45), la.moment(2026, 3, 12, 7, 30)),
            // Before 6 pm: not this night.
            segment(.core, la.moment(2026, 3, 11, 16), la.moment(2026, 3, 11, 17)),
            // 11:30 am to 12:30 pm: only the half hour before noon counts.
            segment(.unspecified, la.moment(2026, 3, 12, 11, 30), la.moment(2026, 3, 12, 12, 30)),
        ]

        let found = await builder(source).sleepSummary(for: la.moment(2026, 3, 12, 15))
        let summary = try XCTUnwrap(found)

        XCTAssertEqual(summary.coreSleepMinutes, 360)
        XCTAssertEqual(summary.deepSleepMinutes, 60)
        XCTAssertEqual(summary.remSleepMinutes, 60)
        XCTAssertEqual(summary.totalSleepMinutes, 510)
        XCTAssertEqual(summary.awakeMinutes, 20)
        XCTAssertEqual(summary.timeInBedMinutes, 525)
        // 510 minutes asleep out of the larger of 525 in bed and 510 + 20 awake.
        XCTAssertEqual(try XCTUnwrap(summary.sleepEfficiencyPercent), 510.0 / 530.0 * 100, accuracy: 0.0001)
    }

    func testNoSleepGivesNoSummary() async {
        let summary = await builder(FakeHealthSource()).sleepSummary(for: la.moment(2026, 3, 12, 15))
        XCTAssertNil(summary)
    }

    func testANightBelongsToTheDayItEndsOnInTheDevicesTimeZone() async throws {
        // 06:00 to 14:00 UTC on March 10: 11 pm to 7 am in Los Angeles, 7 pm to 3 am in Auckland.
        let start = Date(timeIntervalSince1970: 1_773_122_400)
        let night = [segment(.core, start, start.addingTimeInterval(8 * 3600))]
        let now = Date(timeIntervalSince1970: 1_773_316_800) // 2026-03-12 12:00 UTC

        let source = FakeHealthSource()
        source.sleep = night

        let losAngelesRows = try await builder(source, calendar: la).dailyMetrics(newestOffset: 0, oldestOffset: 4, now: now)
        let aucklandRows = try await builder(source, calendar: TestCalendar.auckland).dailyMetrics(newestOffset: 0, oldestOffset: 4, now: now)

        XCTAssertEqual(losAngelesRows.map(\.dateLocal), ["2026-03-10"])
        XCTAssertEqual(losAngelesRows.first?.timezone, "America/Los_Angeles")
        XCTAssertEqual(aucklandRows.map(\.dateLocal), ["2026-03-11"])
        XCTAssertEqual(aucklandRows.first?.timezone, "Pacific/Auckland")
        XCTAssertEqual(losAngelesRows.first?.sleepDurationMin, 480)
        XCTAssertEqual(aucklandRows.first?.sleepDurationMin, 480)

        let sessions = try await builder(source, calendar: TestCalendar.auckland)
            .sleepSessions(from: now - 4 * 86_400, to: now)
        XCTAssertEqual(sessions.map(\.sleepDateLocal), ["2026-03-11"])
    }

    func testSleepSessionsSplitJoinAndTellNapsFromNights() async throws {
        let source = FakeHealthSource()
        source.sleep = [
            // Night of March 12: a 30 minute wake in the middle joins one session.
            segment(.core, la.moment(2026, 3, 11, 23), la.moment(2026, 3, 12, 3)),
            segment(.rem, la.moment(2026, 3, 12, 3, 30), la.moment(2026, 3, 12, 7)),
            // A one hour afternoon sleep on March 11 is a nap.
            segment(.core, la.moment(2026, 3, 11, 14), la.moment(2026, 3, 11, 15)),
            // Four minutes is not a session.
            segment(.core, la.moment(2026, 3, 11, 10, 0), la.moment(2026, 3, 11, 10, 4)),
            // Three hours apart: two sessions, both overnight, both ending on March 10.
            segment(.core, la.moment(2026, 3, 9, 22), la.moment(2026, 3, 10, 1)),
            segment(.core, la.moment(2026, 3, 10, 4), la.moment(2026, 3, 10, 7)),
            // Ends on March 7, before the range: left out.
            segment(.core, la.moment(2026, 3, 6, 23), la.moment(2026, 3, 7, 7)),
        ]

        let sessions = try await builder(source).sleepSessions(from: la.moment(2026, 3, 10, 9), to: la.moment(2026, 3, 12, 15))

        XCTAssertEqual(sessions.map(\.sleepDateLocal), ["2026-03-10", "2026-03-10", "2026-03-11", "2026-03-12"])
        XCTAssertEqual(sessions.map(\.isNap), [false, false, true, false])
        let night = try XCTUnwrap(sessions.last)
        XCTAssertEqual(night.durationSec, 8 * 3600)
        XCTAssertEqual(night.asleepDurationSec, Int(7.5 * 3600))
        XCTAssertEqual(night.remSleepSec, Int(3.5 * 3600))
        XCTAssertEqual(try XCTUnwrap(night.efficiencyPercent), 93.75, accuracy: 0.0001)
    }

    func testSleepSessionUploadHasAStableIdForTheServersUpsert() async throws {
        let source = FakeHealthSource()
        source.sleep = ordinaryNight()
        let uploads = await builder(source).sleepSessionUploads(from: la.moment(2026, 3, 12), to: la.moment(2026, 3, 12, 15))
        XCTAssertEqual(uploads.count, 1)
        XCTAssertEqual(uploads.first?.sessionId, "apple-health-sleep-2026-03-12-2026-03-12T06:00:00.000Z")
        XCTAssertEqual(uploads.first?.startTimeUtc, "2026-03-12T06:00:00.000Z")
        XCTAssertEqual(uploads.first?.endTimeUtc, "2026-03-12T14:00:00.000Z")
        XCTAssertEqual(uploads.first?.isNap, false)
    }

    // MARK: - Heart signals

    func testHeartSignalsComeFromTheHoursAroundTheNight() async throws {
        let source = FakeHealthSource()
        source.sleep = ordinaryNight()
        func hrv(_ value: Double, _ hour: Int, _ minute: Int, day: Int = 12) -> HRVAggregate.Sample {
            let start = la.moment(2026, 3, day, hour, minute)
            return HRVAggregate.Sample(valueMs: value, startDate: start, endDate: start.addingTimeInterval(60), sourceName: "Apple Watch")
        }
        source.hrv = [
            hrv(50, 0, 30), hrv(70, 2, 10), hrv(60, 4, 40),
            hrv(200, 14, 0),             // afternoon: outside the night
            hrv(300, 21, 0, day: 11),    // 9 pm: before the padded window
        ]
        source.restingHeartRate = [(la.moment(2026, 3, 12, 3), 52), (la.moment(2026, 3, 12, 5), 53)]

        let rows = try await builder(source).dailyMetrics(newestOffset: 0, oldestOffset: 0, now: la.moment(2026, 3, 12, 15))
        let row = try XCTUnwrap(rows.first)

        XCTAssertEqual(row.hrvRmssd, 60)
        XCTAssertEqual(row.hrvSampleCount, 3)
        XCTAssertEqual(row.hrvDistinctHourCount, 3)
        XCTAssertEqual(row.hrvRecoveryQualified, true)
        XCTAssertEqual(row.hrvSourceNames, ["Apple Watch"])
        XCTAssertEqual(row.hrvAggregationMethod, "median")
        XCTAssertEqual(row.hrvMeasurementStatistic, "SDNN")
        XCTAssertEqual(row.hrvProviderMetric, "heartRateVariabilitySDNN")
        // The night runs 11 pm to 7 am. The window pads an hour each way: 10 pm to 8 am.
        XCTAssertEqual(row.hrvWindowStartUtc, "2026-03-12T05:00:00.000Z")
        XCTAssertEqual(row.hrvWindowEndUtc, "2026-03-12T15:00:00.000Z")
        XCTAssertEqual(row.hrvSampleStartUtc, "2026-03-12T07:30:00.000Z")
        XCTAssertEqual(row.rhrBpm, 53) // mean 52.5, rounded the way the iPhone app rounds
    }

    func testNoSleepMeansNoOvernightHeartSignals() async throws {
        let source = FakeHealthSource()
        let start = la.moment(2026, 3, 12, 2)
        source.hrv = [HRVAggregate.Sample(valueMs: 60, startDate: start, endDate: start, sourceName: nil)]
        source.restingHeartRate = [(start, 55)]
        let rows = try await builder(source).dailyMetrics(newestOffset: 0, oldestOffset: 0, now: la.moment(2026, 3, 12, 15))
        XCTAssertTrue(rows.isEmpty)
    }

    // MARK: - Totals, VO2 max, vitals

    func testQuietDaysReadZeroAndTypesWithNoSamplesStayOut() async throws {
        let source = FakeHealthSource()
        // Steps on March 8 and 10 only. No active energy anywhere.
        source.buckets[.steps] = [
            DailyValue(start: la.moment(2026, 3, 8), value: 4_000),
            DailyValue(start: la.moment(2026, 3, 10), value: 9_000),
        ]
        let rows = try await builder(source).dailyMetrics(newestOffset: 0, oldestOffset: 4, now: la.moment(2026, 3, 10, 15))

        XCTAssertEqual(rows.map(\.dateLocal), ["2026-03-10", "2026-03-09", "2026-03-08", "2026-03-07", "2026-03-06"])
        XCTAssertEqual(rows.map(\.steps), [9_000, 0, 4_000, 0, 0])
        XCTAssertTrue(rows.allSatisfy { $0.activeEnergyKcal == nil })
    }

    func testDaysStayConsecutiveAcrossDaylightSavingChanges() async throws {
        let source = FakeHealthSource()
        source.fillEveryDay = [.steps: 1]
        let spring = try await builder(source).dailyMetrics(newestOffset: 0, oldestOffset: 4, now: la.moment(2026, 3, 10, 15))
        XCTAssertEqual(spring.map(\.dateLocal), ["2026-03-10", "2026-03-09", "2026-03-08", "2026-03-07", "2026-03-06"])
        let fall = try await builder(source).dailyMetrics(newestOffset: 0, oldestOffset: 3, now: la.moment(2026, 11, 2, 15))
        XCTAssertEqual(fall.map(\.dateLocal), ["2026-11-02", "2026-11-01", "2026-10-31", "2026-10-30"])
    }

    func testAnOlderRequestEndsAtTheEndOfItsNewestDay() async throws {
        let source = FakeHealthSource()
        source.fillEveryDay = [.steps: 1]
        // Days 5 to 7 back from March 10, 3 pm. The totals must reach midnight, not 3 pm.
        let rows = try await builder(source).dailyMetrics(newestOffset: 5, oldestOffset: 7, now: la.moment(2026, 3, 10, 15))
        XCTAssertEqual(rows.map(\.dateLocal), ["2026-03-05", "2026-03-04", "2026-03-03"])
    }

    func testVO2MaxIsReadForTodayOnly() async throws {
        let source = FakeHealthSource()
        source.vo2Max = 48.2
        source.fillEveryDay = [.steps: 1]
        let rows = try await builder(source).dailyMetrics(newestOffset: 0, oldestOffset: 3, now: la.moment(2026, 3, 10, 15))
        XCTAssertEqual(rows.map(\.vo2Max), [48.2, nil, nil, nil])
        XCTAssertEqual(source.vo2Requests, [la.moment(2026, 3, 11)])

        let older = try await builder(source).dailyMetrics(newestOffset: 4, oldestOffset: 6, now: la.moment(2026, 3, 10, 15))
        XCTAssertTrue(older.allSatisfy { $0.vo2Max == nil })
    }

    func testVitalsAverageByTheDayTheyEndOnAndBecomePercents() async throws {
        let source = FakeHealthSource()
        func vital(_ value: Double, _ day: Int, _ hour: Int, _ minute: Int = 0) -> VitalSample {
            VitalSample(endDate: la.moment(2026, 3, day, hour, minute), value: value)
        }
        source.vitals = [
            .bloodOxygen: [vital(0.96, 11, 8), vital(0.98, 11, 20), vital(0.90, 12, 0, 1)],
            .respiratoryRate: [vital(14, 11, 23, 59), vital(16, 11, 1)],
            .bodyFat: [vital(0.205, 11, 7)],
            .bodyWeight: [vital(70.5, 11, 7)],
            .wristTemperature: [vital(35.1, 11, 6)],
        ]
        let rows = try await builder(source).dailyMetrics(newestOffset: 0, oldestOffset: 2, now: la.moment(2026, 3, 12, 15))
        let eleventh = try XCTUnwrap(rows.first { $0.dateLocal == "2026-03-11" })
        let twelfth = try XCTUnwrap(rows.first { $0.dateLocal == "2026-03-12" })

        XCTAssertEqual(try XCTUnwrap(eleventh.bloodOxygenPct), 97, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(twelfth.bloodOxygenPct), 90, accuracy: 0.0001)
        XCTAssertEqual(eleventh.respiratoryRate, 15)
        XCTAssertEqual(try XCTUnwrap(eleventh.bodyFatPct), 20.5, accuracy: 0.0001)
        XCTAssertEqual(eleventh.weightKg, 70.5)
        XCTAssertEqual(eleventh.wristTemperatureC, 35.1)
    }

    func testOnlyTheChosenKindsAreReadOrSent() async throws {
        let source = FakeHealthSource()
        source.sleep = ordinaryNight()
        source.fillEveryDay = [.steps: 5, .activeEnergy: 9]
        source.vitals = [.bodyWeight: [VitalSample(endDate: la.moment(2026, 3, 12, 8), value: 70)]]

        let rows = try await builder(source, kinds: [.steps]).dailyMetrics(newestOffset: 0, oldestOffset: 0, now: la.moment(2026, 3, 12, 15))
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(row.steps, 5)
        XCTAssertNil(row.activeEnergyKcal)
        XCTAssertNil(row.sleepDurationMin)
        XCTAssertNil(row.weightKg)
        let sessions = await builder(source, kinds: [.steps]).sleepSessionUploads(from: la.moment(2026, 3, 12), to: la.moment(2026, 3, 12, 15))
        XCTAssertTrue(sessions.isEmpty)
    }

    func testHeartRateVariabilityAsksForSleepToo() {
        let types = HealthKitDataSource.readTypes(for: [.heartRateVariability]).map(\.identifier)
        XCTAssertEqual(Set(types), ["HKQuantityTypeIdentifierHeartRateVariabilitySDNN", "HKCategoryTypeIdentifierSleepAnalysis"])
        XCTAssertEqual(HealthKitDataSource.readTypes(for: .all).count, 12)
    }
}
