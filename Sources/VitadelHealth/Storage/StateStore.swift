import Foundation

/// A change Health reported that the next sync must cover. Ported from the iPhone app's
/// pending upload: `revision` changes on every merge, so a sync that read the older record
/// cannot clear a change that arrived while it ran.
struct PendingChange: Codable, Equatable, Sendable {
    var earliestChangedAt: Date
    var revision: UUID
}

struct SyncState: Codable, Equatable, Sendable {
    /// The moment the last sync read Health and queued what it found. Nil until the first backfill.
    var syncedThrough: Date?
    /// When the server last accepted an upload.
    var lastUploadAt: Date?
    var pendingChange: PendingChange?
    /// What the app asked to read. Nil means everything.
    var kinds: Set<HealthDataKind>?
}

/// One small JSON file with the sync state. Reads and writes go through a lock, so
/// `status` can read it from any thread.
final class StateStore: @unchecked Sendable {
    private let directory: URL
    private let fileManager: FileManager
    private let lock = NSLock()
    private var cached: SyncState?

    init(directory: URL, fileManager: FileManager = .default) {
        self.directory = directory
        self.fileManager = fileManager
    }

    var state: SyncState {
        lock.lock()
        defer { lock.unlock() }
        return load()
    }

    @discardableResult
    func update(_ change: (inout SyncState) -> Void) throws -> SyncState {
        lock.lock()
        defer { lock.unlock() }
        var next = load()
        change(&next)
        try Files.prepare(directory, fileManager: fileManager)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        try Files.write(try encoder.encode(next), to: fileURL)
        cached = next
        return next
    }

    /// Records a change from Health. Keeps the earliest date.
    @discardableResult
    func mergePendingChange(earliestChangedAt: Date) throws -> PendingChange {
        var merged: PendingChange?
        try update { state in
            let earliest = min(state.pendingChange?.earliestChangedAt ?? earliestChangedAt, earliestChangedAt)
            let change = PendingChange(earliestChangedAt: earliest, revision: UUID())
            state.pendingChange = change
            merged = change
        }
        return merged ?? PendingChange(earliestChangedAt: earliestChangedAt, revision: UUID())
    }

    /// Clears a change only if no newer one arrived since it was read.
    func clearPendingChange(_ change: PendingChange) throws {
        try update { state in
            if state.pendingChange?.revision == change.revision { state.pendingChange = nil }
        }
    }

    func purge() {
        lock.lock()
        defer { lock.unlock() }
        cached = nil
        try? fileManager.removeItem(at: directory)
    }

    // MARK: - Private

    private var fileURL: URL { directory.appendingPathComponent("state-v1.json") }

    private func load() -> SyncState {
        if let cached { return cached }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        let state = (try? decoder.decode(SyncState.self, from: Data(contentsOf: fileURL))) ?? SyncState()
        cached = state
        return state
    }
}
