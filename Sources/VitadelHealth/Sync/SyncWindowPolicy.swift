import Foundation

/// How far back a sync reads, and how it splits a long read into requests.
///
/// The look-back rules are the iPhone app's: `HealthDataSyncService.resolveDaysBack` for a sync
/// started by the app (3 days at least, 2 days of overlap) and `HealthKitBackgroundDeliveryPolicy`
/// for one started by a Health change (2 days at least, 2 days of overlap). The iPhone app stops at
/// 30 days. The package stops at 90, because its first run backfills 90 and a longer gap should
/// not lose days. The iPhone app's largest request is 31 days (today and 30 back), and so is this one.
enum SyncWindowPolicy {
    static let firstSyncDays = 90
    static let maximumDays = 90
    static let maximumDaysPerUpload = 31

    static func daysBack(
        now: Date,
        syncedThrough: Date?,
        earliestChangedAt: Date?
    ) -> Int {
        guard let syncedThrough else { return firstSyncDays }
        let sinceSync = elapsedDays(from: syncedThrough, to: now)
        var days = min(maximumDays, max(3, sinceSync + 2))
        if let earliestChangedAt {
            let sinceChange = elapsedDays(from: earliestChangedAt, to: now)
            days = max(days, max(2, min(maximumDays, sinceChange + 2)))
        }
        return days
    }

    /// Day offsets (0 is today) of each request, newest request first. A read of `daysBack`
    /// covers `daysBack + 1` days, so 90 days back is 91 days in three requests.
    static func chunks(daysBack: Int) -> [ClosedRange<Int>] {
        var result: [ClosedRange<Int>] = []
        var newest = 0
        while newest <= daysBack {
            let oldest = min(daysBack, newest + maximumDaysPerUpload - 1)
            result.append(newest...oldest)
            newest = oldest + 1
        }
        return result
    }

    private static func elapsedDays(from date: Date, to now: Date) -> Int {
        Int(ceil(max(0, now.timeIntervalSince(date)) / 86_400))
    }
}
