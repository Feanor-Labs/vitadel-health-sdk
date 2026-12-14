import Foundation
import HealthKit

/// Answers `HealthDataSource` from the device. This file holds the HealthKit queries the
/// iPhone app runs, one for each question the day logic asks.
final class HealthKitDataSource: HealthDataSource, @unchecked Sendable {
    private let store: HKHealthStore
    private let anchors: AnchorStore

    init(store: HKHealthStore = HKHealthStore(), anchors: AnchorStore) {
        self.store = store
        self.anchors = anchors
    }

    var isAvailable: Bool { HKHealthStore.isHealthDataAvailable() }

    // MARK: - Types

    /// The types to ask the person for. Heart rate variability and resting heart rate need
    /// sleep as well: the night is how the package finds the hours to read.
    static func readTypes(for kinds: Set<HealthDataKind>) -> Set<HKObjectType> {
        var identifiers: [HKObjectType?] = []
        var needsSleep = kinds.contains(.sleep)
        for kind in kinds {
            switch kind {
            case .sleep: break
            case .heartRateVariability:
                needsSleep = true
                identifiers.append(HKQuantityType.quantityType(forIdentifier: .heartRateVariabilitySDNN))
            case .restingHeartRate:
                needsSleep = true
                identifiers.append(HKQuantityType.quantityType(forIdentifier: .restingHeartRate))
            case .steps: identifiers.append(HKQuantityType.quantityType(forIdentifier: .stepCount))
            case .activeEnergy: identifiers.append(HKQuantityType.quantityType(forIdentifier: .activeEnergyBurned))
            case .exerciseMinutes: identifiers.append(HKQuantityType.quantityType(forIdentifier: .appleExerciseTime))
            case .vo2Max: identifiers.append(HKQuantityType.quantityType(forIdentifier: .vo2Max))
            case .respiratoryRate: identifiers.append(HKQuantityType.quantityType(forIdentifier: .respiratoryRate))
            case .bloodOxygen: identifiers.append(HKQuantityType.quantityType(forIdentifier: .oxygenSaturation))
            case .sleepingWristTemperature:
                identifiers.append(HKQuantityType.quantityType(forIdentifier: .appleSleepingWristTemperature))
            case .bodyWeight: identifiers.append(HKQuantityType.quantityType(forIdentifier: .bodyMass))
            case .bodyFat: identifiers.append(HKQuantityType.quantityType(forIdentifier: .bodyFatPercentage))
            case .workouts:
                // Heart rate, energy and distance are read only to measure a workout.
                identifiers.append(HKObjectType.workoutType())
                identifiers.append(contentsOf: [
                    HKQuantityType.quantityType(forIdentifier: .heartRate),
                    HKQuantityType.quantityType(forIdentifier: .activeEnergyBurned),
                    HKQuantityType.quantityType(forIdentifier: .distanceWalkingRunning),
                    HKQuantityType.quantityType(forIdentifier: .distanceCycling),
                    HKQuantityType.quantityType(forIdentifier: .distanceSwimming),
                ])
            }
        }
        if needsSleep { identifiers.append(HKCategoryType.categoryType(forIdentifier: .sleepAnalysis)) }
        return Set(identifiers.compactMap { $0 })
    }

    static func sampleType(for type: ObservedType) -> HKSampleType? {
        switch type {
        case .sleep: return HKCategoryType.categoryType(forIdentifier: .sleepAnalysis)
        case .heartRateVariability: return HKQuantityType.quantityType(forIdentifier: .heartRateVariabilitySDNN)
        case .restingHeartRate: return HKQuantityType.quantityType(forIdentifier: .restingHeartRate)
        case .activeEnergy: return HKQuantityType.quantityType(forIdentifier: .activeEnergyBurned)
        case .steps: return HKQuantityType.quantityType(forIdentifier: .stepCount)
        case .exerciseMinutes: return HKQuantityType.quantityType(forIdentifier: .appleExerciseTime)
        case .workouts: return HKObjectType.workoutType()
        }
    }

    private func quantityType(_ identifier: HKQuantityTypeIdentifier) throws -> HKQuantityType {
        guard let type = HKQuantityType.quantityType(forIdentifier: identifier) else {
            throw VitadelHealthError.unexpected("Health type \(identifier.rawValue) is missing on this OS.")
        }
        return type
    }

    // MARK: - Authorization

    func needsAuthorizationRequest(for kinds: Set<HealthDataKind>) async throws -> Bool {
        let status = try await store.statusForAuthorizationRequest(toShare: [], read: Self.readTypes(for: kinds))
        return status == .shouldRequest
    }

    func requestAuthorization(for kinds: Set<HealthDataKind>) async throws {
        try await store.requestAuthorization(toShare: [], read: Self.readTypes(for: kinds))
    }

    // MARK: - Sleep

    func sleepSegments(in window: DateInterval) async throws -> [SleepSegment] {
        guard let sleepType = HKCategoryType.categoryType(forIdentifier: .sleepAnalysis) else { return [] }
        let predicate = HKQuery.predicateForSamples(withStart: window.start, end: window.end, options: [])
        let descriptor = HKSampleQueryDescriptor(
            predicates: [.categorySample(type: sleepType, predicate: predicate)],
            sortDescriptors: [],
            limit: HKObjectQueryNoLimit
        )
        let samples: [HKCategorySample]
        do {
            samples = try await descriptor.result(for: store)
        } catch let error as HKError where error.code == .errorNoData {
            return []
        }
        return samples.compactMap { sample in
            guard let stage = Self.stage(for: sample.value) else { return nil }
            return SleepSegment(stage: stage, interval: DateInterval(start: sample.startDate, end: sample.endDate))
        }
    }

    private static func stage(for value: Int) -> SleepStage? {
        switch HKCategoryValueSleepAnalysis(rawValue: value) {
        case .inBed: return .inBed
        case .awake: return .awake
        case .asleepCore: return .core
        case .asleepDeep: return .deep
        case .asleepREM: return .rem
        case .asleepUnspecified: return .unspecified
        default: return nil
        }
    }

    // MARK: - Heart

    func hrvSamples(in interval: DateInterval) async throws -> [HRVAggregate.Sample] {
        let type = try quantityType(.heartRateVariabilitySDNN)
        let predicate = HKQuery.predicateForSamples(
            withStart: interval.start,
            end: interval.end,
            options: .strictStartDate
        )
        let descriptor = HKSampleQueryDescriptor(
            predicates: [.quantitySample(type: type, predicate: predicate)],
            sortDescriptors: [SortDescriptor(\.startDate, order: .forward)],
            limit: HKObjectQueryNoLimit
        )
        return try await descriptor.result(for: store).map { sample in
            HRVAggregate.Sample(
                valueMs: sample.quantity.doubleValue(for: HKUnit.secondUnit(with: .milli)),
                startDate: sample.startDate,
                endDate: sample.endDate,
                sourceName: sample.sourceRevision.source.name
            )
        }
    }

    func restingHeartRateValues(in interval: DateInterval) async throws -> [Double] {
        let type = try quantityType(.restingHeartRate)
        let predicate = HKQuery.predicateForSamples(
            withStart: interval.start,
            end: interval.end,
            options: .strictStartDate
        )
        let descriptor = HKSampleQueryDescriptor(
            predicates: [.quantitySample(type: type, predicate: predicate)],
            sortDescriptors: [],
            limit: HKObjectQueryNoLimit
        )
        let unit = HKUnit.count().unitDivided(by: .minute())
        return try await descriptor.result(for: store).map { $0.quantity.doubleValue(for: unit) }
    }

    func latestVO2Max(before end: Date) async throws -> Double? {
        let type = try quantityType(.vo2Max)
        let predicate = HKQuery.predicateForSamples(withStart: nil, end: end, options: .strictEndDate)
        let descriptor = HKSampleQueryDescriptor(
            predicates: [.quantitySample(type: type, predicate: predicate)],
            sortDescriptors: [SortDescriptor(\.startDate, order: .reverse)],
            limit: 1
        )
        let unit = HKUnit.literUnit(with: .milli)
            .unitDivided(by: .gramUnit(with: .kilo))
            .unitDivided(by: .minute())
        return try await descriptor.result(for: store).first?.quantity.doubleValue(for: unit)
    }

    // MARK: - Totals and vitals

    func dailySums(_ metric: CumulativeMetric, from start: Date, to end: Date) async -> [DailyValue] {
        let identifier: HKQuantityTypeIdentifier
        let unit: HKUnit
        switch metric {
        case .steps: (identifier, unit) = (.stepCount, .count())
        case .activeEnergy: (identifier, unit) = (.activeEnergyBurned, .kilocalorie())
        case .exerciseMinutes: (identifier, unit) = (.appleExerciseTime, .minute())
        }
        guard let type = HKQuantityType.quantityType(forIdentifier: identifier) else { return [] }
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: .strictStartDate)
        let store = self.store
        return await withCheckedContinuation { continuation in
            let query = HKStatisticsCollectionQuery(
                quantityType: type,
                quantitySamplePredicate: predicate,
                options: .cumulativeSum,
                anchorDate: start,
                intervalComponents: DateComponents(day: 1)
            )
            query.initialResultsHandler = { _, results, error in
                guard error == nil, let results else {
                    continuation.resume(returning: [])
                    return
                }
                var values: [DailyValue] = []
                results.enumerateStatistics(from: start, to: end) { statistics, _ in
                    guard let quantity = statistics.sumQuantity() else { return }
                    values.append(DailyValue(start: statistics.startDate, value: quantity.doubleValue(for: unit)))
                }
                continuation.resume(returning: values)
            }
            store.execute(query)
        }
    }

    func vitalSamples(_ metric: VitalMetric, from start: Date, to end: Date) async -> [VitalSample] {
        let identifier: HKQuantityTypeIdentifier
        let unit: HKUnit
        switch metric {
        case .respiratoryRate: (identifier, unit) = (.respiratoryRate, .count().unitDivided(by: .minute()))
        case .bloodOxygen: (identifier, unit) = (.oxygenSaturation, .percent())
        case .wristTemperature: (identifier, unit) = (.appleSleepingWristTemperature, .degreeCelsius())
        case .bodyWeight: (identifier, unit) = (.bodyMass, .gramUnit(with: .kilo))
        case .bodyFat: (identifier, unit) = (.bodyFatPercentage, .percent())
        }
        guard let type = HKQuantityType.quantityType(forIdentifier: identifier) else { return [] }
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: [])
        let descriptor = HKSampleQueryDescriptor(
            predicates: [.quantitySample(type: type, predicate: predicate)],
            sortDescriptors: [],
            limit: HKObjectQueryNoLimit
        )
        guard let samples = try? await descriptor.result(for: store) else { return [] }
        return samples
            .filter { $0.quantity.is(compatibleWith: unit) }
            .map { VitalSample(endDate: $0.endDate, value: $0.quantity.doubleValue(for: unit)) }
    }

    // MARK: - Workouts

    func workouts(from start: Date, to end: Date) async throws -> [WorkoutSample] {
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: .strictStartDate)
        let descriptor = HKSampleQueryDescriptor(
            predicates: [.workout(predicate)],
            sortDescriptors: [SortDescriptor(\.startDate, order: .forward)],
            limit: HKObjectQueryNoLimit
        )
        return try await descriptor.result(for: store).map(Self.sample(from:))
    }

    private static func sample(from workout: HKWorkout) -> WorkoutSample {
        func sum(_ identifier: HKQuantityTypeIdentifier, _ unit: HKUnit) -> Double? {
            guard let type = HKQuantityType.quantityType(forIdentifier: identifier) else { return nil }
            return workout.statistics(for: type)?.sumQuantity()?.doubleValue(for: unit)
        }
        let beatsPerMinute = HKUnit.count().unitDivided(by: .minute())
        let heartRate = HKQuantityType.quantityType(forIdentifier: .heartRate).flatMap { workout.statistics(for: $0) }
        // Statistics first. A workout saved the old way carries only the totals.
        let distance = sum(.distanceWalkingRunning, .meter())
            ?? sum(.distanceCycling, .meter())
            ?? sum(.distanceSwimming, .meter())
            ?? workout.totalDistance?.doubleValue(for: .meter())
        let energy = sum(.activeEnergyBurned, .kilocalorie())
            ?? workout.totalEnergyBurned?.doubleValue(for: .kilocalorie())
        return WorkoutSample(
            id: workout.uuid.uuidString,
            type: workoutType(for: workout.workoutActivityType),
            start: workout.startDate,
            end: workout.endDate,
            duration: workout.duration,
            distanceMeters: distance,
            activeEnergyKcal: energy,
            averageHeartRate: heartRate?.averageQuantity()?.doubleValue(for: beatsPerMinute),
            maximumHeartRate: heartRate?.maximumQuantity()?.doubleValue(for: beatsPerMinute),
            isIndoor: (workout.metadata?[HKMetadataKeyIndoorWorkout] as? NSNumber)?.boolValue,
            timeZoneIdentifier: workout.metadata?[HKMetadataKeyTimeZone] as? String
        )
    }

    /// The upload's type names. Anything not listed is `other`.
    static func workoutType(for activity: HKWorkoutActivityType) -> String {
        switch activity {
        case .running: return "running"
        case .walking: return "walking"
        case .hiking: return "hiking"
        case .cycling: return "cycling"
        case .swimming: return "swimming"
        case .traditionalStrengthTraining, .functionalStrengthTraining: return "strength"
        case .highIntensityIntervalTraining: return "hiit"
        case .yoga: return "yoga"
        case .rowing: return "rowing"
        case .elliptical: return "elliptical"
        default: return "other"
        }
    }

    // MARK: - Changes

    func collectChanges(
        for type: ObservedType,
        record: @Sendable (Date) async throws -> Void
    ) async throws {
        guard let sampleType = Self.sampleType(for: type) else { return }
        let anchor = anchors.anchor(for: sampleType)
        // With no anchor yet, look back 30 days instead of at all of history.
        let predicate = anchor == nil
            ? HKQuery.predicateForSamples(
                withStart: Calendar.current.date(byAdding: .day, value: -30, to: Date()),
                end: nil,
                options: .strictStartDate
            )
            : nil
        let descriptor = HKAnchoredObjectQueryDescriptor(
            predicates: [HKSamplePredicate<HKSample>.sample(type: sampleType, predicate: predicate)],
            anchor: anchor,
            limit: HKObjectQueryNoLimit
        )
        let result = try await descriptor.result(for: store)
        var dates = result.addedSamples.map(\.startDate)
        if !result.deletedObjects.isEmpty { dates.append(Date()) }
        // Record the change before saving the anchor: a crash in between re-reads, never loses.
        if let earliest = dates.min() { try await record(earliest) }
        try anchors.save(result.newAnchor, for: sampleType)
    }
}
