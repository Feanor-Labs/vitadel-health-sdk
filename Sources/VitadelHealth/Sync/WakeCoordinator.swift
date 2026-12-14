import Foundation

/// What a wake needs from the sync engine.
protocol WakeEngine: Sendable {
    func recordChange(for type: ObservedType) async
    func sync() async throws -> SyncResult
    var hasWork: Bool { get }
}

extension SyncEngine: WakeEngine {}

/// Runs the sync for a Health wake, and holds each wake's completion handler until the work ends.
///
/// Apple's rule is to call the handler when the work is done, and iOS suspends the app soon after.
/// So a wake records its change, waits a few seconds for more wakes (one change often brings
/// several), runs one sync for all of them, and releases every handler when that sync ends. A slow
/// sync releases its handlers at the cap anyway, because iOS punishes an app that holds them too long.
/// Each handler runs exactly once.
actor WakeCoordinator {
    static let burstWindow: UInt64 = 3_000_000_000
    static let releaseCap: UInt64 = 20_000_000_000
    static let retryDelay: UInt64 = 60_000_000_000

    private final class Waiter: @unchecked Sendable {
        private let lock = NSLock()
        private var handler: (@Sendable () -> Void)?
        var timer: Task<Void, Never>?

        init(_ handler: @escaping @Sendable () -> Void) { self.handler = handler }

        func release() {
            lock.lock()
            let run = handler
            handler = nil
            lock.unlock()
            timer?.cancel()
            run?()
        }
    }

    private let engine: any WakeEngine
    private let burstWindow: UInt64
    private let releaseCap: UInt64
    private let retryDelay: UInt64
    private var waiting: [Waiter] = []
    private var burstRunning = false
    private var retryTask: Task<Void, Never>?

    init(
        engine: any WakeEngine,
        burstWindow: UInt64 = WakeCoordinator.burstWindow,
        releaseCap: UInt64 = WakeCoordinator.releaseCap,
        retryDelay: UInt64 = WakeCoordinator.retryDelay
    ) {
        self.engine = engine
        self.burstWindow = burstWindow
        self.releaseCap = releaseCap
        self.retryDelay = retryDelay
    }

    /// A Health wake. `done` is Health's completion handler. It runs once, when the sync for this
    /// wake ends or the cap passes, whichever comes first.
    func wake(for type: ObservedType, done: @escaping @Sendable () -> Void) async {
        let waiter = Waiter(done)
        let cap = releaseCap
        waiter.timer = Task {
            try? await Task.sleep(nanoseconds: cap)
            guard !Task.isCancelled else { return }
            waiter.release()
        }
        waiting.append(waiter)
        await engine.recordChange(for: type)
        startBurstIfIdle(window: burstWindow)
    }

    /// Syncs if there is work, with no handler to release. Run at launch.
    func syncIfWork() {
        guard engine.hasWork else { return }
        startBurstIfIdle(window: 0)
    }

    func stop() {
        retryTask?.cancel()
        retryTask = nil
        for waiter in waiting { waiter.release() }
        waiting.removeAll()
    }

    // MARK: - Private

    private func startBurstIfIdle(window: UInt64) {
        guard !burstRunning else { return }
        burstRunning = true
        Task { await self.runBursts(firstWindow: window) }
    }

    /// One burst: wait, sync once, release everyone who was waiting when the sync began.
    /// Wakes that arrive during the sync wait for the next burst.
    private func runBursts(firstWindow: UInt64) async {
        var window = firstWindow
        repeat {
            if window > 0 { try? await Task.sleep(nanoseconds: window) }
            let batch = waiting
            waiting.removeAll()
            let outcome = await runSync()
            for waiter in batch { waiter.release() }
            window = burstWindow
            if case .retry = outcome { scheduleRetry() }
        } while !waiting.isEmpty
        burstRunning = false
    }

    private enum Outcome { case finished, retry }

    private func runSync() async -> Outcome {
        do {
            _ = try await engine.sync()
            return engine.hasWork ? .retry : .finished
        } catch let error as VitadelHealthError {
            return Self.worthRetrying(error) ? .retry : .finished
        } catch {
            return .finished
        }
    }

    private func scheduleRetry() {
        retryTask?.cancel()
        let delay = retryDelay
        retryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled else { return }
            await self?.syncIfWork()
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
