import Foundation

/// What one `sync()` did.
public struct SyncResult: Equatable, Sendable {
    /// Days of data read and sent in this sync.
    public let days: Int
    /// Sleep sessions read and sent in this sync.
    public let sleepSessions: Int
    /// Workouts read and sent in this sync.
    public let workouts: Int
    /// Requests the server accepted in this sync, including older ones taken from the queue.
    public let uploads: Int
    /// Requests still waiting in the queue.
    public let pendingUploads: Int
}

/// Where the package stands. Read it any time.
public struct VitadelHealthStatus: Equatable, Sendable {
    public let isConnected: Bool
    /// When the server last accepted an upload.
    public let lastSyncAt: Date?
    /// Requests waiting in the file queue.
    public let pendingUploads: Int
}
