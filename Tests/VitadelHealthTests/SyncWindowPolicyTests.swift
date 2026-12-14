import XCTest
@testable import VitadelHealth

final class SyncWindowPolicyTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_786_586_400)
    private let day: TimeInterval = 86_400

    func testFirstSyncBackfillsNinetyDays() {
        XCTAssertEqual(SyncWindowPolicy.daysBack(now: now, syncedThrough: nil, earliestChangedAt: nil), 90)
    }

    func testLaterSyncsOverlapTwoDaysAndNeverReadUnderThree() {
        XCTAssertEqual(SyncWindowPolicy.daysBack(now: now, syncedThrough: now, earliestChangedAt: nil), 3)
        XCTAssertEqual(SyncWindowPolicy.daysBack(now: now, syncedThrough: now - 5 * day, earliestChangedAt: nil), 7)
        XCTAssertEqual(SyncWindowPolicy.daysBack(now: now, syncedThrough: now - 400 * day, earliestChangedAt: nil), 90)
    }

    func testAnEarlierHealthChangeWidensTheRead() {
        XCTAssertEqual(SyncWindowPolicy.daysBack(now: now, syncedThrough: now, earliestChangedAt: now - 10 * day), 12)
        XCTAssertEqual(SyncWindowPolicy.daysBack(now: now, syncedThrough: now - 20 * day, earliestChangedAt: now - 1 * day), 22)
    }

    func testRequestsHoldAtMostThirtyOneDaysAndCoverEveryDayOnce() {
        let chunks = SyncWindowPolicy.chunks(daysBack: 90)
        XCTAssertEqual(chunks, [0...30, 31...61, 62...90])
        XCTAssertEqual(chunks.flatMap { Array($0) }, Array(0...90))
        XCTAssertEqual(SyncWindowPolicy.chunks(daysBack: 30), [0...30])
        XCTAssertEqual(SyncWindowPolicy.chunks(daysBack: 3), [0...3])
    }
}
