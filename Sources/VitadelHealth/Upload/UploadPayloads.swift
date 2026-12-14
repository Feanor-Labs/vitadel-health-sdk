import Foundation

// These shapes are the body of `POST /api/v1/sdk/apple-health`. The server reads them with the
// same code it uses for the Vitadel iPhone app, so a field name or a type that drifts here
// changes the scores. The contract test compares them to the server's own type block.

/// One day of Apple Health data. A nil field is left out of the JSON.
struct DailyMetricsUpload: Encodable, Equatable {
    var dateLocal: String
    var timezone: String
    var sleepDurationMin: Int?
    var deepSleepMin: Int?
    var remSleepMin: Int?
    var coreSleepMin: Int?
    var sleepEfficiency: Double?
    var steps: Double?
    var activeEnergyKcal: Double?
    var exerciseMinutes: Double?
    var hrvRmssd: Double?
    var hrvSampleCount: Int?
    var hrvDistinctHourCount: Int?
    var hrvWindowStartUtc: String?
    var hrvWindowEndUtc: String?
    var hrvSampleStartUtc: String?
    var hrvSampleEndUtc: String?
    var hrvAggregationMethod: String?
    var hrvMeasurementStatistic: String?
    var hrvProviderMetric: String?
    var hrvRecoveryQualified: Bool?
    var hrvSourceNames: [String]?
    var rhrBpm: Int?
    var vo2Max: Double?
    /// Breaths a minute, the day's average.
    var respiratoryRate: Double?
    /// Blood oxygen as a percent, such as 97.
    var bloodOxygenPct: Double?
    /// Sleeping wrist temperature in degrees Celsius, on the day the night ends.
    var wristTemperatureC: Double?
    var weightKg: Double?
    /// Body fat as a percent, such as 21.5.
    var bodyFatPct: Double?

    init(dateLocal: String, timezone: String) {
        self.dateLocal = dateLocal
        self.timezone = timezone
    }

    /// True when the row carries no measurement at all.
    var hasNoMeasurements: Bool {
        var copy = self
        copy.dateLocal = ""
        copy.timezone = ""
        return copy == DailyMetricsUpload(dateLocal: "", timezone: "")
    }
}

struct SleepSessionUpload: Encodable, Equatable {
    var sessionId: String
    var dateLocal: String
    var timezone: String
    var startTimeUtc: String
    var endTimeUtc: String
    var durationSec: Int
    var asleepDurationSec: Int
    var deepSleepSec: Int
    var remSleepSec: Int
    var coreSleepSec: Int
    var awakeSec: Int
    var efficiency: Double?
    var isNap: Bool
}

/// The request body. The iPhone app sends `workouts` empty too: it does not read workouts.
struct UploadBody: Encodable, Equatable {
    let workouts: [String] = []
    var dailyMetrics: [DailyMetricsUpload]
    var sleepSessions: [SleepSessionUpload]

    var isEmpty: Bool { dailyMetrics.isEmpty && sleepSessions.isEmpty }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }
}

/// `200 { accepted: { workouts, days, sleepSessions } }`
struct UploadAccepted: Decodable, Equatable {
    struct Counts: Decodable, Equatable {
        var workouts: Int?
        var days: Int?
        var sleepSessions: Int?
    }
    var accepted: Counts?
}

extension Date {
    /// The format the iPhone app sends: UTC, with fractional seconds.
    var vitadelISO8601: String {
        formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }
}
