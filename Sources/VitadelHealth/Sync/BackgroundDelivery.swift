import Foundation
import HealthKit

/// Watches Health for changes and sends them. The types, the `.immediate` frequency, the
/// 20-second wait that joins a burst of changes and the 60-second retry are the iPhone app's
/// (`HealthKitBackgroundDeliveryManager`).
actor BackgroundDelivery {
    static let debounce: UInt64 = 20_000_000_000
    static let retry: UInt64 = 60_000_000_000

    private let store: HKHealthStore
    private let engine: SyncEngine
    private let debounce: UInt64
    private let retry: UInt64
    private let log: @Sendable (String) -> Void
    private var queries: [HKObserverQuery] = []
    private var registered: [HKSampleType] = []
    private var uploadTask: Task<Void, Never>?

    init(
        store: HKHealthStore,
        engine: SyncEngine,
        debounce: UInt64 = BackgroundDelivery.debounce,
        retry: UInt64 = BackgroundDelivery.retry,
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.log = log
        self.store = store
        self.engine = engine
        self.debounce = debounce
        self.retry = retry
    }

    /// Registers an observer query for each type and turns on background delivery for it.
    /// Run at every launch: observer queries do not outlive the process.
    func start(kinds: Set<HealthDataKind>) {
        stopQueries()
        let log = self.log
        for type in ObservedType.allCases where kinds.contains(type.kind) {
            guard let sampleType = HealthKitDataSource.sampleType(for: type) else { continue }
            let query = HKObserverQuery(sampleType: sampleType, predicate: nil) { [weak self] _, completion, error in
                // The system waits for this call. Make it exactly once, on every path.
                let done = CompletionOnce(completion)
                guard error == nil, let self else {
                    done.call()
                    return
                }
                Task {
                    await self.handleChange(type)
                    done.call()
                }
            }
            store.execute(query)
            queries.append(query)
            store.enableBackgroundDelivery(for: sampleType, frequency: .immediate) { _, error in
                // Without the HealthKit background-delivery entitlement this fails here and nowhere else.
                if let error { log("Background delivery was refused for \(sampleType.identifier): \(error)") }
            }
            if !registered.contains(sampleType) { registered.append(sampleType) }
        }
        scheduleUpload(after: 0)
    }

    func stop() {
        stopQueries()
        for sampleType in registered {
            store.disableBackgroundDelivery(for: sampleType) { _, _ in }
        }
        registered.removeAll()
        uploadTask?.cancel()
        uploadTask = nil
    }

    private func stopQueries() {
        for query in queries { store.stop(query) }
        queries.removeAll()
    }

    private func handleChange(_ type: ObservedType) async {
        await engine.recordChange(for: type)
        scheduleUpload(after: debounce)
    }

    private func scheduleUpload(after delay: UInt64) {
        uploadTask?.cancel()
        uploadTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled else { return }
            await self?.upload()
        }
    }

    private func upload() async {
        guard engine.hasWork else { return }
        do {
            _ = try await engine.sync()
            if engine.hasWork { scheduleUpload(after: debounce) }
        } catch let error as VitadelHealthError {
            if Self.worthRetrying(error) { scheduleUpload(after: retry) }
        } catch {
            return
        }
    }

    /// A lost network or a server fault may pass. A missing token, a full plan or an
    /// unasked permission needs the app, so waiting would only repeat the failure.
    static func worthRetrying(_ error: VitadelHealthError) -> Bool {
        switch error {
        case .noNetwork: return true
        case .serverRefused(let status, _): return status == 429 || status >= 500
        default: return false
        }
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
