import Foundation

/// A kind of Health data the package can read. Pass a set to `requestAuthorization(_:)`
/// to read fewer than all of them.
public enum HealthDataKind: String, CaseIterable, Sendable, Codable {
    /// Sleep nights and naps, with stages.
    case sleep
    /// Overnight heart rate variability (SDNN). Reads sleep too, to find the night.
    case heartRateVariability
    /// Overnight resting heart rate. Reads sleep too, to find the night.
    case restingHeartRate
    case steps
    case activeEnergy
    case exerciseMinutes
    case vo2Max
    case respiratoryRate
    case bloodOxygen
    case sleepingWristTemperature
    case bodyWeight
    case bodyFat
    /// Workouts, with duration, distance, energy and average and maximum heart rate.
    /// Reads heart rate, active energy and distance too, only to measure the workouts.
    case workouts
}

extension Set where Element == HealthDataKind {
    /// Every kind the package reads.
    public static var all: Set<HealthDataKind> { Set(HealthDataKind.allCases) }
}
