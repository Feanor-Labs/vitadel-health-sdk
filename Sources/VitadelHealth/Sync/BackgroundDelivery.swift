import Foundation
import HealthKit

/// Watches Health for changes. The types, the `.immediate` frequency and the retry follow the
/// iPhone app (`HealthKitBackgroundDeliveryManager`). What happens on a wake lives in `WakeCoordinator`.
actor BackgroundDelivery {
    private let store: HKHealthStore
    private let coordinator: WakeCoordinator
    private let log: @Sendable (String) -> Void
    private var queries: [HKObserverQuery] = []
    private var registered: [HKSampleType] = []

    init(store: HKHealthStore, coordinator: WakeCoordinator, log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.store = store
        self.coordinator = coordinator
        self.log = log
    }

    /// Registers an observer query for each type and turns on background delivery for it.
    /// Run at every launch: observer queries do not outlive the process.
    func start(kinds: Set<HealthDataKind>) {
        stopQueries()
        let log = self.log
        let coordinator = self.coordinator
        for type in ObservedType.allCases where kinds.contains(type.kind) {
            guard let sampleType = HealthKitDataSource.sampleType(for: type) else { continue }
            let query = HKObserverQuery(sampleType: sampleType, predicate: nil) { _, completion, error in
                // Health waits for this call. Make it exactly once, on every path.
                let done = CompletionOnce(completion)
                guard error == nil else {
                    done.call()
                    return
                }
                Task { await coordinator.wake(for: type) { done.call() } }
            }
            store.execute(query)
            queries.append(query)
            store.enableBackgroundDelivery(for: sampleType, frequency: .immediate) { _, error in
                // Without the HealthKit background-delivery entitlement this fails here and nowhere else.
                if let error { log("Background delivery was refused for \(sampleType.identifier): \(error)") }
            }
            if !registered.contains(sampleType) { registered.append(sampleType) }
        }
        Task { await coordinator.syncIfWork() }
    }

    func stop() async {
        stopQueries()
        for sampleType in registered {
            try? await store.disableBackgroundDelivery(for: sampleType)
        }
        registered.removeAll()
        await coordinator.stop()
    }

    private func stopQueries() {
        for query in queries { store.stop(query) }
        queries.removeAll()
    }
}

/// Wraps the observer's completion handler so it runs once.
private final class CompletionOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (() -> Void)?

    init(_ handler: @escaping () -> Void) { self.handler = handler }

    func call() {
        lock.lock()
        let run = handler
        handler = nil
        lock.unlock()
        run?()
    }
}
