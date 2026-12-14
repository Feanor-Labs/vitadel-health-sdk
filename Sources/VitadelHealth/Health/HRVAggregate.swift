import Foundation

/// Ported unchanged from the Vitadel iPhone app (`HealthKitHRVAggregate`).
/// One night's heart rate variability: the median of the night's SDNN samples,
/// qualified for recovery use when there are at least three samples in two distinct hours.
struct HRVAggregate: Equatable, Sendable {
    struct Sample: Equatable, Sendable {
        let valueMs: Double
        let startDate: Date
        let endDate: Date
        let sourceName: String?
    }

    static let minimumRecoverySampleCount = 3
    static let minimumRecoveryDistinctHourCount = 2
    static let aggregationMethod = "median"
    static let providerMetric = "heartRateVariabilitySDNN"
    static let measurementStatistic = "SDNN"

    let valueMs: Double
    let sampleCount: Int
    let distinctHourCount: Int
    let windowStart: Date
    let windowEnd: Date
    let sampleStart: Date?
    let sampleEnd: Date?
    let sourceNames: [String]
    let isRecoveryQualified: Bool

    static func make(
        samples: [Sample],
        window: DateInterval,
        calendar: Calendar
    ) -> HRVAggregate? {
        let validSamples = samples
            .filter { $0.valueMs.isFinite && $0.valueMs > 0 }
            .sorted { $0.startDate < $1.startDate }

        guard !validSamples.isEmpty else { return nil }

        let values = validSamples.map(\.valueMs)
        let distinctHours = distinctHourKeys(for: validSamples, calendar: calendar)
        let sourceNames = Array(
            Set(
                validSamples.compactMap { sample -> String? in
                    guard let sourceName = sample.sourceName?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !sourceName.isEmpty
                    else {
                        return nil
                    }
                    return sourceName
                }
            )
        ).sorted()

        return HRVAggregate(
            valueMs: median(values),
            sampleCount: validSamples.count,
            distinctHourCount: distinctHours.count,
            windowStart: window.start,
            windowEnd: window.end,
            sampleStart: validSamples.first?.startDate,
            sampleEnd: validSamples.last?.endDate,
            sourceNames: sourceNames,
            isRecoveryQualified: validSamples.count >= minimumRecoverySampleCount &&
                distinctHours.count >= minimumRecoveryDistinctHourCount
        )
    }

    private static func distinctHourKeys(for samples: [Sample], calendar: Calendar) -> Set<String> {
        Set(samples.map { sample in
            let components = calendar.dateComponents([.year, .month, .day, .hour], from: sample.startDate)
            return "\(components.year ?? 0)-\(components.month ?? 0)-\(components.day ?? 0)-\(components.hour ?? 0)"
        })
    }

    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        let mid = sorted.count / 2
        if sorted.count.isMultiple(of: 2) {
            return (sorted[mid - 1] + sorted[mid]) / 2
        }
        return sorted[mid]
    }
}
