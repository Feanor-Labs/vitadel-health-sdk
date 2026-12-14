import XCTest
@testable import VitadelHealth

/// Cases from the iPhone app's tests (`HealthSignalNormalizationTests`, `SleepIntervalUtilsTests`),
/// plus the edges of the HRV qualification rule.
final class HeartAndIntervalTests: XCTestCase {
    private let utc = TestCalendar.utc

    private func sample(_ value: Double, minutes: Double, start: Date, source: String? = "Apple Watch") -> HRVAggregate.Sample {
        HRVAggregate.Sample(
            valueMs: value,
            startDate: start.addingTimeInterval(minutes * 60),
            endDate: start.addingTimeInterval((minutes + 1) * 60),
            sourceName: source
        )
    }

    func testHRVAggregateUsesMedianAndRecoveryQualification() throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let window = DateInterval(start: start, end: start.addingTimeInterval(4 * 3600))
        let samples = [sample(80, minutes: 15, start: start), sample(40, minutes: 75, start: start), sample(60, minutes: 130, start: start)]

        let aggregate = try XCTUnwrap(HRVAggregate.make(samples: samples, window: window, calendar: utc))

        XCTAssertEqual(aggregate.valueMs, 60)
        XCTAssertEqual(aggregate.sampleCount, 3)
        XCTAssertEqual(aggregate.distinctHourCount, 3)
        XCTAssertTrue(aggregate.isRecoveryQualified)
        XCTAssertEqual(aggregate.sourceNames, ["Apple Watch"])
    }

    func testHRVMedianOfAnEvenCountIsTheMeanOfTheMiddleTwo() throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let window = DateInterval(start: start, end: start.addingTimeInterval(4 * 3600))
        let samples = [10, 20, 30, 100].enumerated().map { sample(Double($1), minutes: Double($0) * 70, start: start) }
        XCTAssertEqual(try XCTUnwrap(HRVAggregate.make(samples: samples, window: window, calendar: utc)).valueMs, 25)
    }

    func testHRVNeedsThreeSamplesInTwoHours() throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let window = DateInterval(start: start, end: start.addingTimeInterval(4 * 3600))

        let twoSamples = [sample(50, minutes: 5, start: start), sample(60, minutes: 95, start: start)]
        XCTAssertFalse(try XCTUnwrap(HRVAggregate.make(samples: twoSamples, window: window, calendar: utc)).isRecoveryQualified)

        // Three samples inside one clock hour: enough samples, too few hours.
        let oneHour = [sample(50, minutes: 5, start: start), sample(60, minutes: 10, start: start), sample(55, minutes: 15, start: start)]
        let aggregate = try XCTUnwrap(HRVAggregate.make(samples: oneHour, window: window, calendar: utc))
        XCTAssertEqual(aggregate.distinctHourCount, 1)
        XCTAssertFalse(aggregate.isRecoveryQualified)
    }

    func testHRVIgnoresInvalidSamplesAndBlankSourceNames() throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let window = DateInterval(start: start, end: start.addingTimeInterval(4 * 3600))
        let samples = [
            sample(.nan, minutes: 5, start: start), sample(0, minutes: 10, start: start),
            sample(-3, minutes: 15, start: start), sample(42, minutes: 20, start: start, source: "  "),
        ]
        let aggregate = try XCTUnwrap(HRVAggregate.make(samples: samples, window: window, calendar: utc))
        XCTAssertEqual(aggregate.sampleCount, 1)
        XCTAssertEqual(aggregate.sourceNames, [])
        XCTAssertNil(HRVAggregate.make(samples: [sample(0, minutes: 1, start: start)], window: window, calendar: utc))
    }

    func testMergeJoinsOverlappingAndTouchingIntervals() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let intervals = [
            DateInterval(start: base, end: base + 10), DateInterval(start: base + 5, end: base + 15),
            DateInterval(start: base + 20, end: base + 30), DateInterval(start: base + 30, end: base + 40),
        ]
        let merged = SleepIntervals.merge(intervals)
        XCTAssertEqual(merged, [DateInterval(start: base, end: base + 15), DateInterval(start: base + 20, end: base + 40)])
        XCTAssertEqual(SleepIntervals.totalDuration(intervals), 35, accuracy: 0.0001)
    }

    func testOvernightIntervalUsesTheMainClusterAndPadsAnHour() throws {
        let target = utc.moment(2026, 7, 7)
        let evening = utc.moment(2026, 7, 6, 23)
        let wake = utc.moment(2026, 7, 7, 7)
        let metricWindow = DateInterval(start: utc.moment(2026, 7, 6, 20), end: utc.moment(2026, 7, 7, 10))

        let interval = try XCTUnwrap(SleepIntervals.overnightRecoveryInterval(
            from: [
                DateInterval(start: evening, end: evening.addingTimeInterval(3 * 3600)),
                DateInterval(start: evening.addingTimeInterval(3.5 * 3600), end: wake),
            ],
            for: target, calendar: utc, metricWindow: metricWindow
        ))

        XCTAssertEqual(interval.start, evening.addingTimeInterval(-3600))
        XCTAssertEqual(interval.end, wake.addingTimeInterval(3600))
    }

    func testOvernightIntervalIsHeldInsideTheMetricWindowAndNeedsTwoHoursOfSleep() {
        let target = utc.moment(2026, 7, 7)
        let metricWindow = DateInterval(start: utc.moment(2026, 7, 6, 20), end: utc.moment(2026, 7, 7, 10))

        // Sleep from 20:30 to 09:30 pads to 19:30 to 10:30, then the window clips it.
        let long = DateInterval(start: utc.moment(2026, 7, 6, 20, 30), end: utc.moment(2026, 7, 7, 9, 30))
        let clipped = SleepIntervals.overnightRecoveryInterval(from: [long], for: target, calendar: utc, metricWindow: metricWindow)
        XCTAssertEqual(clipped, metricWindow)

        let short = DateInterval(start: utc.moment(2026, 7, 7, 1), end: utc.moment(2026, 7, 7, 2, 30))
        XCTAssertNil(SleepIntervals.overnightRecoveryInterval(from: [short], for: target, calendar: utc, metricWindow: metricWindow))
    }
}
