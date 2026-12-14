import Foundation

/// Works out a day's Health payload from known samples. This is the iPhone app's logic
/// (`HealthKitManager+RecoverySignals`, `AppleHealthDailyVitals` and the payload builder in
/// `VitadelAPIClient+AppleHealthUpload`), moved off HealthKit queries so tests can feed it samples.
///
/// A day belongs to the device's calendar and time zone. A night belongs to the day it ends on.
struct DailySummaryBuilder: Sendable {
    let source: any HealthDataSource
    let calendar: Calendar
    let kinds: Set<HealthDataKind>
    let log: @Sendable (String) -> Void

    private var timezone: String { calendar.timeZone.identifier }

    // MARK: - Windows

    /// The night before `date`: 6 pm the day before to noon.
    func sleepWindow(for date: Date) -> DateInterval {
        let noon = calendar.date(bySettingHour: 12, minute: 0, second: 0, of: date) ?? date
        let sixPMBase = calendar.date(bySettingHour: 18, minute: 0, second: 0, of: date) ?? date
        let sixPMPreviousDay = calendar.date(byAdding: .day, value: -1, to: sixPMBase) ?? sixPMBase
        return DateInterval(start: sixPMPreviousDay, end: noon)
    }

    /// Where heart signals may be read for the night that ends on `date`: 8 pm the day before to 10 am.
    func recoveryMetricWindow(for date: Date) -> DateInterval {
        let previousDay = calendar.date(byAdding: .day, value: -1, to: date) ?? date
        let start = calendar.date(bySettingHour: 20, minute: 0, second: 0, of: previousDay) ?? previousDay
        let end = calendar.date(bySettingHour: 10, minute: 0, second: 0, of: date) ?? date
        return DateInterval(start: start, end: end)
    }

    /// The day as `YYYY-MM-DD` in the device's time zone.
    func dateKey(_ date: Date) -> String {
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        let parts = gregorian.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    // MARK: - Sleep

    /// The night that ends on `date`. Merges intervals for each stage so two sources
    /// recording the same night do not count twice.
    func sleepSummary(for date: Date) async -> SleepSummary? {
        let window = sleepWindow(for: date)
        let segments: [SleepSegment]
        do {
            segments = try await source.sleepSegments(in: window)
        } catch {
            return nil
        }

        var intervalsByStage: [SleepStage: [DateInterval]] = [:]
        for segment in segments {
            guard let clipped = segment.interval.intersection(with: window) else { continue }
            intervalsByStage[segment.stage, default: []].append(clipped)
        }

        func duration(for stage: SleepStage) -> TimeInterval {
            SleepIntervals.totalDuration(intervalsByStage[stage] ?? [])
        }

        let asleepIntervals = SleepStage.asleep.flatMap { intervalsByStage[$0] ?? [] }
        let totalSleepMinutes = Int(SleepIntervals.totalDuration(asleepIntervals) / 60)
        guard totalSleepMinutes > 0 else { return nil }

        return SleepSummary(
            totalSleepMinutes: totalSleepMinutes,
            deepSleepMinutes: Int(duration(for: .deep) / 60),
            remSleepMinutes: Int(duration(for: .rem) / 60),
            coreSleepMinutes: Int(duration(for: .core) / 60),
            awakeMinutes: Int(duration(for: .awake) / 60),
            timeInBedMinutes: Int(duration(for: .inBed) / 60)
        )
    }

    /// Sleep sessions whose end falls on a day from `startDate` to `endDate`. Asleep samples less
    /// than two hours apart join one session. A session under five minutes is dropped. It is a
    /// nap when it is under three hours and its midpoint falls between 10 am and 8 pm.
    func sleepSessions(from startDate: Date, to endDate: Date) async throws -> [SleepSessionSummary] {
        let lowerBound = min(startDate, endDate)
        let upperBound = max(startDate, endDate)
        let rangeStart = calendar.startOfDay(for: lowerBound)
        let rangeEnd = calendar.date(
            byAdding: .day,
            value: 1,
            to: calendar.startOfDay(for: upperBound)
        ) ?? upperBound
        let queryWindow = DateInterval(
            start: rangeStart.addingTimeInterval(-18 * 60 * 60),
            end: rangeEnd
        )

        let segments = try await source.sleepSegments(in: queryWindow)

        let asleepIntervals = segments.compactMap { segment -> DateInterval? in
            guard SleepStage.asleep.contains(segment.stage) else { return nil }
            return segment.interval.intersection(with: queryWindow)
        }

        let clusters = sleepSessionClusters(from: asleepIntervals)
        guard !clusters.isEmpty else { return [] }

        let startKey = dateKey(rangeStart)
        let endKey = dateKey(upperBound)

        func duration(for stage: SleepStage, in interval: DateInterval) -> TimeInterval {
            let intervals = segments.compactMap { segment -> DateInterval? in
                guard segment.stage == stage else { return nil }
                return segment.interval.intersection(with: interval)
            }
            return SleepIntervals.totalDuration(intervals)
        }

        var summaries: [SleepSessionSummary] = []
        for cluster in clusters {
            guard let first = cluster.first, let last = cluster.last else { continue }
            let sessionInterval = DateInterval(start: first.start, end: last.end)
            let sleepDateLocal = dateKey(sessionInterval.end)
            guard sleepDateLocal >= startKey && sleepDateLocal <= endKey else { continue }

            let asleepDuration = SleepIntervals.totalDuration(cluster)
            guard asleepDuration >= 5 * 60 else { continue }

            let midpoint = Date(
                timeIntervalSince1970: (
                    sessionInterval.start.timeIntervalSince1970 +
                    sessionInterval.end.timeIntervalSince1970
                ) / 2
            )
            let midpointHour = calendar.component(.hour, from: midpoint)
            let isNightHours = midpointHour >= 20 || midpointHour < 10
            let isNap = asleepDuration < 3 * 60 * 60 && !isNightHours

            let deep = duration(for: .deep, in: sessionInterval)
            let rem = duration(for: .rem, in: sessionInterval)
            let core = duration(for: .core, in: sessionInterval)
            let awake = duration(for: .awake, in: sessionInterval)
            let inBed = duration(for: .inBed, in: sessionInterval)
            let opportunity = max(inBed, asleepDuration + awake, sessionInterval.duration)
            let efficiency: Double? = opportunity > 0
                ? min(100, max(0, (asleepDuration / opportunity) * 100))
                : nil

            summaries.append(
                SleepSessionSummary(
                    startDate: sessionInterval.start,
                    endDate: sessionInterval.end,
                    sleepDateLocal: sleepDateLocal,
                    isNap: isNap,
                    durationSec: Int(sessionInterval.duration.rounded()),
                    asleepDurationSec: Int(asleepDuration.rounded()),
                    deepSleepSec: Int(deep.rounded()),
                    remSleepSec: Int(rem.rounded()),
                    coreSleepSec: Int(core.rounded()),
                    awakeSec: Int(awake.rounded()),
                    efficiencyPercent: efficiency
                )
            )
        }

        return summaries.sorted { $0.startDate < $1.startDate }
    }

    private func sleepSessionClusters(
        from intervals: [DateInterval],
        gapLimit: TimeInterval = 2 * 60 * 60
    ) -> [[DateInterval]] {
        let merged = SleepIntervals.merge(intervals)
        guard !merged.isEmpty else { return [] }

        var clusters: [[DateInterval]] = []
        var current: [DateInterval] = [merged[0]]

        for interval in merged.dropFirst() {
            let previous = current[current.count - 1]
            if interval.start.timeIntervalSince(previous.end) <= gapLimit {
                current.append(interval)
            } else {
                clusters.append(current)
                current = [interval]
            }
        }

        clusters.append(current)
        return clusters
    }

    // MARK: - Overnight heart signals

    /// The window around the night that ends on `date`, where HRV and resting heart rate are read.
    func overnightRecoveryInterval(for date: Date) async throws -> DateInterval? {
        let window = sleepWindow(for: date)
        let segments = try await source.sleepSegments(in: window)
        let asleepIntervals = segments.compactMap { segment -> DateInterval? in
            guard SleepStage.asleep.contains(segment.stage) else { return nil }
            return segment.interval.intersection(with: window)
        }
        guard !asleepIntervals.isEmpty else { return nil }

        return SleepIntervals.overnightRecoveryInterval(
            from: asleepIntervals,
            for: date,
            calendar: calendar,
            metricWindow: recoveryMetricWindow(for: date)
        )
    }

    func hrvAggregate(for date: Date) async throws -> HRVAggregate? {
        guard let interval = try await overnightRecoveryInterval(for: date) else { return nil }
        let samples = try await source.hrvSamples(in: interval)
        return HRVAggregate.make(samples: samples, window: interval, calendar: calendar)
    }

    /// The mean of the night's resting heart rate samples.
    func restingHeartRate(for date: Date) async throws -> Double? {
        guard let interval = try await overnightRecoveryInterval(for: date) else { return nil }
        let values = try await source.restingHeartRateValues(in: interval)
            .filter { $0.isFinite && $0 > 0 }
        guard !values.isEmpty else { return nil }
        return values.reduce(0, +) / Double(values.count)
    }

    // MARK: - Days

    /// The days from `newestOffset` to `oldestOffset` days before `now`, newest first in the
    /// result. A day with no measurement at all is left out.
    ///
    /// Totals (steps, energy, exercise) read zero on a quiet day, so the server never takes a rest
    /// day for a missing one. A type with no samples at all in the range stays out: nothing
    /// records it. VO2 max is read for today only.
    func dailyMetrics(
        newestOffset: Int,
        oldestOffset: Int,
        now: Date
    ) async throws -> [DailyMetricsUpload] {
        precondition(newestOffset <= oldestOffset)
        guard let range = span(newestOffset: newestOffset, oldestOffset: oldestOffset, now: now) else { return [] }
        let rangeStart = range.start
        let rangeEnd = range.end

        async let steps = totals(.steps, from: rangeStart, to: rangeEnd)
        async let activeEnergy = totals(.activeEnergy, from: rangeStart, to: rangeEnd)
        async let exercise = totals(.exerciseMinutes, from: rangeStart, to: rangeEnd)
        async let vitals = vitalAverages(from: rangeStart, to: rangeEnd)
        let (stepsByDay, energyByDay, exerciseByDay, vitalsByDay) = await (steps, activeEnergy, exercise, vitals)

        let offsets = Array(newestOffset...oldestOffset)
        let dates = offsets.compactMap { calendar.date(byAdding: .day, value: -$0, to: now) }
        let keys = dates.map(dateKey)
        let stepsFilled = Self.zeroFilled(stepsByDay, days: keys)
        let energyFilled = Self.zeroFilled(energyByDay, days: keys)
        let exerciseFilled = Self.zeroFilled(exerciseByDay, days: keys)

        var rows: [DailyMetricsUpload] = []
        for offset in offsets {
            try Task.checkCancellation()
            guard let date = calendar.date(byAdding: .day, value: -offset, to: now) else { continue }
            let dateLocal = dateKey(date)
            var row = DailyMetricsUpload(dateLocal: dateLocal, timezone: timezone)

            if kinds.contains(.sleep), let summary = await sleepSummary(for: date) {
                row.sleepDurationMin = summary.totalSleepMinutes
                row.deepSleepMin = summary.deepSleepMinutes
                row.remSleepMin = summary.remSleepMinutes
                row.coreSleepMin = summary.coreSleepMinutes
                row.sleepEfficiency = summary.sleepEfficiencyPercent
            }

            if kinds.contains(.heartRateVariability) {
                do {
                    if let hrv = try await hrvAggregate(for: date) {
                        Self.apply(hrv, to: &row)
                    }
                } catch {
                    log("HRV read failed for \(dateLocal): \(error)")
                }
            }

            if kinds.contains(.restingHeartRate) {
                do {
                    row.rhrBpm = try await restingHeartRate(for: date).map { Int($0.rounded()) }
                } catch {
                    log("Resting heart rate read failed for \(dateLocal): \(error)")
                }
            }

            if offset == 0, kinds.contains(.vo2Max) {
                do {
                    row.vo2Max = try await latestVO2Max(on: date)
                } catch {
                    log("VO2 max read failed for \(dateLocal): \(error)")
                }
            }

            row.steps = stepsFilled[dateLocal]
            row.activeEnergyKcal = energyFilled[dateLocal]
            row.exerciseMinutes = exerciseFilled[dateLocal]
            row.respiratoryRate = vitalsByDay[.respiratoryRate]?[dateLocal]
            // Health keeps percentages as fractions. The upload sends percents.
            row.bloodOxygenPct = vitalsByDay[.bloodOxygen]?[dateLocal].map { $0 * 100 }
            row.wristTemperatureC = vitalsByDay[.wristTemperature]?[dateLocal]
            row.weightKg = vitalsByDay[.bodyWeight]?[dateLocal]
            row.bodyFatPct = vitalsByDay[.bodyFat]?[dateLocal].map { $0 * 100 }

            if !row.hasNoMeasurements { rows.append(row) }
        }
        return rows
    }

    /// The sleep sessions that end on the same days, in the upload's shape.
    func sleepSessionUploads(from startDate: Date, to endDate: Date) async -> [SleepSessionUpload] {
        guard kinds.contains(.sleep) else { return [] }
        let sessions: [SleepSessionSummary]
        do {
            sessions = try await sleepSessions(from: startDate, to: endDate)
        } catch {
            log("Sleep session read failed: \(error)")
            return []
        }
        return sessions.map { session in
            SleepSessionUpload(
                sessionId: ["apple-health-sleep", session.sleepDateLocal, session.startDate.vitadelISO8601]
                    .joined(separator: "-"),
                dateLocal: session.sleepDateLocal,
                timezone: timezone,
                startTimeUtc: session.startDate.vitadelISO8601,
                endTimeUtc: session.endDate.vitadelISO8601,
                durationSec: session.durationSec,
                asleepDurationSec: session.asleepDurationSec,
                deepSleepSec: session.deepSleepSec,
                remSleepSec: session.remSleepSec,
                coreSleepSec: session.coreSleepSec,
                awakeSec: session.awakeSec,
                efficiency: session.efficiencyPercent,
                isNap: session.isNap
            )
        }
    }

    // MARK: - Workouts

    /// The workouts that start from `start` up to `end`, in the upload's shape. A workout carries
    /// its own time zone when Health recorded one, and the device's otherwise.
    func workoutUploads(from start: Date, to end: Date) async -> [WorkoutUpload] {
        guard kinds.contains(.workouts) else { return [] }
        let samples: [WorkoutSample]
        do {
            samples = try await source.workouts(from: start, to: end)
        } catch {
            log("Workout read failed: \(error)")
            return []
        }
        return samples.sorted { $0.start < $1.start }.map { sample in
            WorkoutUpload(
                activityId: sample.id,
                type: sample.type,
                startTimeUtc: sample.start.vitadelISO8601,
                timezone: sample.timeZoneIdentifier ?? timezone,
                durationSec: Int(sample.duration.rounded()),
                elapsedTimeSec: Int(sample.end.timeIntervalSince(sample.start).rounded()),
                distanceM: sample.distanceMeters.flatMap { $0 > 0 ? $0 : nil },
                calories: sample.activeEnergyKcal.flatMap { $0 > 0 ? $0 : nil },
                avgHr: sample.averageHeartRate.flatMap { $0 > 0 ? Int($0.rounded()) : nil },
                maxHr: sample.maximumHeartRate.flatMap { $0 > 0 ? Int($0.rounded()) : nil },
                isIndoor: sample.isIndoor
            )
        }
    }

    /// The span a request covers: from the start of its oldest day to its end. A request that
    /// holds today ends now. An older one ends at midnight after its newest day.
    func span(newestOffset: Int, oldestOffset: Int, now: Date) -> DateInterval? {
        guard
            let oldest = calendar.date(byAdding: .day, value: -oldestOffset, to: now),
            let newest = calendar.date(byAdding: .day, value: -newestOffset, to: now)
        else { return nil }
        let start = calendar.startOfDay(for: oldest)
        let end = newestOffset == 0
            ? now
            : calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: newest)) ?? newest
        return DateInterval(start: start, end: max(start, end))
    }

    // MARK: - Pieces

    private static func apply(_ hrv: HRVAggregate, to row: inout DailyMetricsUpload) {
        row.hrvRmssd = hrv.valueMs
        row.hrvSampleCount = hrv.sampleCount
        row.hrvDistinctHourCount = hrv.distinctHourCount
        row.hrvWindowStartUtc = hrv.windowStart.vitadelISO8601
        row.hrvWindowEndUtc = hrv.windowEnd.vitadelISO8601
        row.hrvSampleStartUtc = hrv.sampleStart?.vitadelISO8601
        row.hrvSampleEndUtc = hrv.sampleEnd?.vitadelISO8601
        row.hrvAggregationMethod = HRVAggregate.aggregationMethod
        row.hrvMeasurementStatistic = HRVAggregate.measurementStatistic
        row.hrvProviderMetric = HRVAggregate.providerMetric
        row.hrvRecoveryQualified = hrv.isRecoveryQualified
        row.hrvSourceNames = hrv.sourceNames.isEmpty ? nil : hrv.sourceNames
    }

    /// The newest VO2 max from a sample that ended by the end of `date`.
    private func latestVO2Max(on date: Date) async throws -> Double? {
        let endOfDay = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: date)) ?? date
        guard let value = try await source.latestVO2Max(before: endOfDay) else { return nil }
        return value > 0 ? value : nil
    }

    private func totals(_ metric: CumulativeMetric, from start: Date, to end: Date) async -> [String: Double] {
        guard kinds.contains(metric.kind) else { return [:] }
        var values: [String: Double] = [:]
        for bucket in await source.dailySums(metric, from: start, to: end) {
            values[dateKey(bucket.start)] = bucket.value
        }
        return values
    }

    /// The mean of a vital's samples for each local day the samples end on.
    private func vitalAverages(from start: Date, to end: Date) async -> [VitalMetric: [String: Double]] {
        var result: [VitalMetric: [String: Double]] = [:]
        for metric in VitalMetric.allCases where kinds.contains(metric.kind) {
            var sums: [String: (total: Double, count: Int)] = [:]
            for sample in await source.vitalSamples(metric, from: start, to: end) {
                sums[dateKey(sample.endDate), default: (0, 0)].total += sample.value
                sums[dateKey(sample.endDate), default: (0, 0)].count += 1
            }
            result[metric] = sums.mapValues { $0.total / Double($0.count) }
        }
        return result
    }

    private static func zeroFilled(_ values: [String: Double], days: [String]) -> [String: Double] {
        guard !values.isEmpty else { return values }
        var filled = values
        for day in days where filled[day] == nil {
            filled[day] = 0
        }
        return filled
    }
}

extension CumulativeMetric {
    var kind: HealthDataKind {
        switch self {
        case .steps: return .steps
        case .activeEnergy: return .activeEnergy
        case .exerciseMinutes: return .exerciseMinutes
        }
    }
}

extension VitalMetric {
    var kind: HealthDataKind {
        switch self {
        case .respiratoryRate: return .respiratoryRate
        case .bloodOxygen: return .bloodOxygen
        case .wristTemperature: return .sleepingWristTemperature
        case .bodyWeight: return .bodyWeight
        case .bodyFat: return .bodyFat
        }
    }
}
