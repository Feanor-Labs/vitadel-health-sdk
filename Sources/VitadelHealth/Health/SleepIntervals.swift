import Foundation

/// Ported unchanged from the Vitadel iPhone app (`SleepIntervalUtils`) except that the
/// unused `totalAsleepSeconds` helper is left out.
enum SleepIntervals {
    /// Merges overlapping or touching intervals. Health sleep samples overlap across
    /// sources, and counting them twice inflates sleep.
    static func merge(_ intervals: [DateInterval]) -> [DateInterval] {
        guard !intervals.isEmpty else { return [] }

        let sorted = intervals.sorted { a, b in
            if a.start == b.start { return a.end < b.end }
            return a.start < b.start
        }

        var merged: [DateInterval] = []
        merged.reserveCapacity(sorted.count)

        var current = sorted[0]
        for interval in sorted.dropFirst() {
            if interval.start <= current.end {
                current = DateInterval(start: current.start, end: max(current.end, interval.end))
            } else {
                merged.append(current)
                current = interval
            }
        }
        merged.append(current)
        return merged
    }

    static func totalDuration(_ intervals: [DateInterval]) -> TimeInterval {
        merge(intervals).reduce(0) { $0 + $1.duration }
    }

    /// The overnight window to read heart signals from: the main sleep cluster of the
    /// night that ends on `date`, padded by an hour and held inside `metricWindow`.
    /// Nil when there is no believable overnight sleep.
    static func overnightRecoveryInterval(
        from asleepIntervals: [DateInterval],
        for date: Date,
        calendar: Calendar,
        metricWindow: DateInterval? = nil,
        clusterGapLimit: TimeInterval = 2 * 60 * 60,
        minimumClusterSleep: TimeInterval = 2 * 60 * 60,
        padding: TimeInterval = 60 * 60
    ) -> DateInterval? {
        let merged = merge(asleepIntervals)
        guard !merged.isEmpty else { return nil }

        let startOfDay = calendar.startOfDay(for: date)
        let overnightCandidates = merged.enumerated()
            .filter { _, interval in interval.end > startOfDay }

        guard let seed = overnightCandidates.max(by: { lhs, rhs in
            lhs.element.duration < rhs.element.duration
        }) else {
            return nil
        }

        var clusterStart = seed.offset
        var clusterEnd = seed.offset

        while clusterStart > 0 {
            let previous = merged[clusterStart - 1]
            let current = merged[clusterStart]
            let gap = current.start.timeIntervalSince(previous.end)
            guard gap <= clusterGapLimit else { break }
            clusterStart -= 1
        }

        while clusterEnd < merged.count - 1 {
            let current = merged[clusterEnd]
            let next = merged[clusterEnd + 1]
            let gap = next.start.timeIntervalSince(current.end)
            guard gap <= clusterGapLimit else { break }
            clusterEnd += 1
        }

        let cluster = Array(merged[clusterStart...clusterEnd])
        let totalSleep = cluster.reduce(0) { $0 + $1.duration }
        guard totalSleep >= minimumClusterSleep else { return nil }

        let unpadded = DateInterval(
            start: cluster.first?.start ?? seed.element.start,
            end: cluster.last?.end ?? seed.element.end
        )

        let defaultMetricWindow: DateInterval = {
            let previousDay = calendar.date(byAdding: .day, value: -1, to: date) ?? date
            let start = calendar.date(bySettingHour: 20, minute: 0, second: 0, of: previousDay) ?? previousDay
            let end = calendar.date(bySettingHour: 10, minute: 0, second: 0, of: date) ?? date
            return DateInterval(start: start, end: end)
        }()

        let boundedWindow = metricWindow ?? defaultMetricWindow
        let padded = DateInterval(
            start: max(boundedWindow.start, unpadded.start.addingTimeInterval(-padding)),
            end: min(boundedWindow.end, unpadded.end.addingTimeInterval(padding))
        )

        guard padded.duration > 0 else { return nil }
        return padded
    }
}
