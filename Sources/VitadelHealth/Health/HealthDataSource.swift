import Foundation

/// A day's total, keyed by the start of the day bucket Health gave it.
struct DailyValue: Equatable, Sendable {
    let start: Date
    let value: Double
}

/// One reading of a vital, with the time it ended.
struct VitalSample: Equatable, Sendable {
    let endDate: Date
    let value: Double
}

/// A workout in plain values. `type` is already one of the upload's names.
struct WorkoutSample: Equatable, Sendable {
    let id: String
    let type: String
    let start: Date
    let end: Date
    let duration: TimeInterval
    let distanceMeters: Double?
    let activeEnergyKcal: Double?
    let averageHeartRate: Double?
    let maximumHeartRate: Double?
    let isIndoor: Bool?
    /// The time zone the workout was recorded in, when Health says.
    let timeZoneIdentifier: String?
}

enum CumulativeMetric: Sendable, CaseIterable {
    case steps, activeEnergy, exerciseMinutes
}

/// Vitals that become a day's average. Values come back in the unit the iPhone app reads:
/// percentages as fractions, temperature in Celsius, weight in kilograms, rate per minute.
enum VitalMetric: Sendable, CaseIterable {
    case respiratoryRate, bloodOxygen, wristTemperature, bodyWeight, bodyFat
}

/// The types background delivery watches. This is the list in the iPhone app.
enum ObservedType: Sendable, CaseIterable {
    case sleep, heartRateVariability, restingHeartRate, activeEnergy, steps, exerciseMinutes, workouts

    var kind: HealthDataKind {
        switch self {
        case .sleep: return .sleep
        case .heartRateVariability: return .heartRateVariability
        case .restingHeartRate: return .restingHeartRate
        case .activeEnergy: return .activeEnergy
        case .steps: return .steps
        case .exerciseMinutes: return .exerciseMinutes
        case .workouts: return .workouts
        }
    }
}

/// Everything the package asks of Health, in plain values. `HealthKitDataSource` answers from
/// the device. The tests answer from known samples, so the day logic runs without HealthKit.
protocol HealthDataSource: Sendable {
    var isAvailable: Bool { get }
    /// True when the person has not yet seen the permission sheet for these kinds.
    func needsAuthorizationRequest(for kinds: Set<HealthDataKind>) async throws -> Bool
    func requestAuthorization(for kinds: Set<HealthDataKind>) async throws

    /// Sleep samples that overlap `window`. Not clipped.
    func sleepSegments(in window: DateInterval) async throws -> [SleepSegment]
    /// HRV (SDNN) samples that start inside `interval`, oldest first.
    func hrvSamples(in interval: DateInterval) async throws -> [HRVAggregate.Sample]
    /// Resting heart rate samples (beats a minute) that start inside `interval`.
    func restingHeartRateValues(in interval: DateInterval) async throws -> [Double]
    /// The newest VO2 max (mL/kg/min) from a sample that ends before `end`.
    func latestVO2Max(before end: Date) async throws -> Double?
    /// Daily sums of a cumulative type, one bucket for each day that has samples.
    func dailySums(_ metric: CumulativeMetric, from start: Date, to end: Date) async -> [DailyValue]
    /// Workouts that start inside the range.
    func workouts(from start: Date, to end: Date) async throws -> [WorkoutSample]
    /// Samples of a vital that overlap the range.
    func vitalSamples(_ metric: VitalMetric, from start: Date, to end: Date) async -> [VitalSample]

    /// Runs the anchored query for a type. Calls `record` with the earliest changed date when
    /// something changed, then saves the new anchor. A deletion counts as a change now.
    func collectChanges(
        for type: ObservedType,
        record: @Sendable (Date) async throws -> Void
    ) async throws
}
