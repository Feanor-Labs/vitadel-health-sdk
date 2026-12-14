import Foundation

/// Reads Health, queues what it reads, sends the queue. One sync runs at a time: a second
/// call joins the one in progress.
actor SyncEngine {
    private let source: any HealthDataSource
    private let tokens: TokenManager
    private let client: APIClient
    private let queue: UploadQueue
    private let state: StateStore
    private let calendar: @Sendable () -> Calendar
    private let now: @Sendable () -> Date
    private let log: @Sendable (String) -> Void
    private var running: Task<SyncResult, Error>?

    init(
        source: any HealthDataSource,
        tokens: TokenManager,
        client: APIClient,
        queue: UploadQueue,
        state: StateStore,
        calendar: @escaping @Sendable () -> Calendar = { Calendar.current },
        now: @escaping @Sendable () -> Date = { Date() },
        log: @escaping @Sendable (String) -> Void
    ) {
        self.source = source
        self.tokens = tokens
        self.client = client
        self.queue = queue
        self.state = state
        self.calendar = calendar
        self.now = now
        self.log = log
    }

    // MARK: - Authorization

    func requestAuthorization(_ kinds: Set<HealthDataKind>) async throws {
        guard !kinds.isEmpty else { throw VitadelHealthError.unexpected("No Health data kinds were chosen.") }
        guard source.isAvailable else { throw VitadelHealthError.healthDataUnavailable }
        do {
            try await source.requestAuthorization(for: kinds)
        } catch {
            throw VitadelHealthError.unexpected("Health authorization failed: \(error.localizedDescription)")
        }
        try wrapStorage { try state.update { $0.kinds = kinds } }
    }

    // MARK: - Sync

    func sync() async throws -> SyncResult {
        if let running { return try await running.value }
        let task = Task { try await self.performSync() }
        running = task
        defer { running = nil }
        return try await task.value
    }

    /// Stops a sync in progress and waits for it, so a purge cannot race it.
    func cancelAndWait() async {
        let task = running
        task?.cancel()
        _ = try? await task?.value
    }

    /// A change from Health that no sync has read yet, or a request still in the queue.
    nonisolated var hasWork: Bool { state.state.pendingChange != nil || queue.count > 0 }

    /// Notes a change Health reported, for the next sync to cover.
    func recordChange(for type: ObservedType) async {
        do {
            try await source.collectChanges(for: type) { [state] date in
                try state.mergePendingChange(earliestChangedAt: date)
            }
        } catch {
            log("Change check failed for \(type): \(error)")
        }
    }

    // MARK: - Private

    private func performSync() async throws -> SyncResult {
        guard tokens.isConnected else { throw VitadelHealthError.notConnected }
        guard source.isAvailable else { throw VitadelHealthError.healthDataUnavailable }
        let kinds = state.state.kinds ?? .all
        do {
            if try await source.needsAuthorizationRequest(for: kinds) { throw VitadelHealthError.accessNotRequested }
        } catch let error as VitadelHealthError {
            throw error
        } catch {
            throw VitadelHealthError.unexpected("Health authorization check failed: \(error.localizedDescription)")
        }

        for type in ObservedType.allCases where kinds.contains(type.kind) {
            await recordChange(for: type)
        }

        let current = state.state
        let syncStart = now()
        let calendar = calendar()
        let daysBack = SyncWindowPolicy.daysBack(
            now: syncStart,
            syncedThrough: current.syncedThrough,
            earliestChangedAt: current.pendingChange?.earliestChangedAt
        )
        let builder = DailySummaryBuilder(source: source, calendar: calendar, kinds: kinds, log: log)

        var days = 0
        var sleepSessions = 0
        for range in SyncWindowPolicy.chunks(daysBack: daysBack).reversed() {
            try Task.checkCancellation()
            let body = try await buildBody(range, builder: builder, now: syncStart, calendar: calendar)
            guard !body.isEmpty else { continue }
            try wrapStorage {
                try queue.enqueue(body.encoded(), windowKey: windowKey(range, now: syncStart, builder: builder, calendar: calendar))
            }
            days += body.dailyMetrics.count
            sleepSessions += body.sleepSessions.count
        }

        // The queue holds the data now, so the read counts as done even if sending fails.
        try wrapStorage {
            try state.update { $0.syncedThrough = syncStart }
            if let pending = current.pendingChange { try state.clearPendingChange(pending) }
        }

        let uploads = try await sendQueue()
        return SyncResult(days: days, sleepSessions: sleepSessions, uploads: uploads, pendingUploads: queue.count)
    }

    private func buildBody(
        _ range: ClosedRange<Int>,
        builder: DailySummaryBuilder,
        now: Date,
        calendar: Calendar
    ) async throws -> UploadBody {
        let rows = try await builder.dailyMetrics(newestOffset: range.lowerBound, oldestOffset: range.upperBound, now: now)
        guard
            let oldest = calendar.date(byAdding: .day, value: -range.upperBound, to: now),
            let newest = calendar.date(byAdding: .day, value: -range.lowerBound, to: now)
        else { return UploadBody(dailyMetrics: [], sleepSessions: []) }
        let sessions = await builder.sleepSessionUploads(from: oldest, to: newest)
        return UploadBody(dailyMetrics: rows, sleepSessions: sessions)
    }

    private func windowKey(
        _ range: ClosedRange<Int>,
        now: Date,
        builder: DailySummaryBuilder,
        calendar: Calendar
    ) -> String {
        let oldest = calendar.date(byAdding: .day, value: -range.upperBound, to: now) ?? now
        let newest = calendar.date(byAdding: .day, value: -range.lowerBound, to: now) ?? now
        return "\(builder.dateKey(oldest))-to-\(builder.dateKey(newest))"
    }

    /// Sends the queue, oldest first. An entry leaves the queue when the server accepts it.
    /// The server refuses some bodies for good (400, 413, 422): those leave too, because
    /// sending them again cannot work.
    private func sendQueue() async throws -> Int {
        var accepted = 0
        for entry in queue.entries() {
            try Task.checkCancellation()
            guard let body = try? entry.body() else {
                queue.remove(entry)
                continue
            }
            do {
                try await send(body)
            } catch let error as VitadelHealthError {
                if case .serverRefused(let status, _) = error, [400, 413, 422].contains(status) {
                    queue.remove(entry)
                }
                throw error
            }
            queue.remove(entry)
            accepted += 1
            try wrapStorage { try state.update { $0.lastUploadAt = now() } }
        }
        return accepted
    }

    private func send(_ body: Data) async throws {
        let token = try await tokens.validToken()
        do {
            _ = try await client.uploadAppleHealth(body: body, token: token)
        } catch VitadelHealthError.tokenExpired {
            let replacement = try await tokens.replacement(for: token)
            _ = try await client.uploadAppleHealth(body: body, token: replacement)
        }
    }

    @discardableResult
    private func wrapStorage<T>(_ work: () throws -> T) throws -> T {
        do { return try work() } catch let error as VitadelHealthError { throw error } catch {
            throw VitadelHealthError.unexpected("Could not write the package's files: \(error.localizedDescription)")
        }
    }
}
