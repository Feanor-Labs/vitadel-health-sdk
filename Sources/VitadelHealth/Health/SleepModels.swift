import Foundation

/// A sleep stage, named for what the iPhone app reads from `HKCategoryValueSleepAnalysis`.
enum SleepStage: Sendable {
    case inBed, awake, core, deep, rem, unspecified

    static let asleep: [SleepStage] = [.core, .deep, .rem, .unspecified]
}

/// One sleep sample, free of HealthKit types so the day logic can run on known data.
struct SleepSegment: Equatable, Sendable {
    let stage: SleepStage
    let interval: DateInterval
}

/// A night's sleep for one day, from `fetchSleepData(for:)` in the iPhone app.
/// The iPhone app's client-side sleep score is not ported: it never sends it.
struct SleepSummary: Equatable, Sendable {
    let totalSleepMinutes: Int
    let deepSleepMinutes: Int
    let remSleepMinutes: Int
    let coreSleepMinutes: Int
    let awakeMinutes: Int
    let timeInBedMinutes: Int

    var sleepOpportunityMinutes: Int {
        max(timeInBedMinutes, totalSleepMinutes + awakeMinutes)
    }

    var sleepEfficiencyPercent: Double? {
        guard timeInBedMinutes > 0 || awakeMinutes > 0 else { return nil }
        let opportunityMinutes = sleepOpportunityMinutes
        guard opportunityMinutes > 0 else { return nil }
        return min(100, max(0, (Double(totalSleepMinutes) / Double(opportunityMinutes)) * 100))
    }
}

/// One run of sleep (a night or a nap), from `fetchSleepSessions` in the iPhone app.
struct SleepSessionSummary: Equatable, Sendable {
    let startDate: Date
    let endDate: Date
    let sleepDateLocal: String
    let isNap: Bool
    let durationSec: Int
    let asleepDurationSec: Int
    let deepSleepSec: Int
    let remSleepSec: Int
    let coreSleepSec: Int
    let awakeSec: Int
    let efficiencyPercent: Double?
}
