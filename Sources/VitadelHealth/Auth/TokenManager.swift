import Foundation

/// Owns the token: stores it, renews it before it runs out, and asks the app for a new one
/// when it has expired or the server refused it.
actor TokenManager {
    /// Refresh when less than this is left.
    static let refreshWindow: TimeInterval = 7 * 24 * 60 * 60

    private let store: any TokenStoring
    private let client: APIClient
    private let renewCallback: @Sendable () -> (@Sendable () async -> String?)?
    private let now: @Sendable () -> Date
    private let log: @Sendable (String) -> Void
    private var inFlight: Task<String, Error>?

    init(
        store: any TokenStoring,
        client: APIClient,
        renewCallback: @escaping @Sendable () -> (@Sendable () async -> String?)?,
        now: @escaping @Sendable () -> Date = { Date() },
        log: @escaping @Sendable (String) -> Void
    ) {
        self.store = store
        self.client = client
        self.renewCallback = renewCallback
        self.now = now
        self.log = log
    }

    nonisolated var isConnected: Bool { store.load() != nil }

    // MARK: - Connect and disconnect

    /// Stores the token the app's server minted. One refresh call then tells the package when it
    /// expires. A token the server refuses is not kept.
    func connect(token: String) async throws {
        guard !token.isEmpty else { throw VitadelHealthError.tokenExpired }
        try store.save(StoredToken(token: token, expiresAt: nil))
        do {
            try await refresh(StoredToken(token: token, expiresAt: nil))
        } catch let error as VitadelHealthError {
            switch error {
            case .tokenExpired:
                store.clear()
                throw error
            case .serverRefused(let status, _) where (400..<500).contains(status) && status != 429:
                store.clear()
                throw error
            default:
                // No network or a server fault: keep the token. The first sync learns the expiry.
                log("Connected without an expiry date: \(error)")
            }
        }
    }

    /// Ends the session on the server, best effort, and forgets the token.
    func disconnect() async {
        inFlight?.cancel()
        inFlight = nil
        if let stored = store.load() {
            do { try await client.deleteSession(token: stored.token) } catch {
                log("The server session was not deleted: \(error)")
            }
        }
        store.clear()
    }

    // MARK: - Tokens for requests

    /// A token that is good to send now. Refreshes when under a week is left.
    func validToken() async throws -> String {
        try await singleFlight { try await self.resolveToken() }
    }

    /// The server refused `rejected`. Asks the app for another. A refresh cannot help:
    /// the server would refuse the old token.
    func replacement(for rejected: String) async throws -> String {
        try await singleFlight { try await self.askApp(unlessReplaced: rejected) }
    }

    // MARK: - Private

    private func singleFlight(_ work: @escaping @Sendable () async throws -> String) async throws -> String {
        if let inFlight { return try await inFlight.value }
        let task = Task { try await work() }
        inFlight = task
        defer { inFlight = nil }
        return try await task.value
    }

    private func resolveToken() async throws -> String {
        guard let stored = store.load() else { throw VitadelHealthError.notConnected }
        let current = now()
        if let expiresAt = stored.expiresAt, expiresAt <= current {
            return try await askApp(unlessReplaced: nil)
        }
        let timeLeft = stored.expiresAt.map { $0.timeIntervalSince(current) }
        guard timeLeft == nil || timeLeft! < Self.refreshWindow else { return stored.token }
        do {
            return try await refresh(stored)
        } catch VitadelHealthError.tokenExpired {
            return try await askApp(unlessReplaced: stored.token)
        } catch {
            // The token still has life, or its expiry is unknown. Let the upload find out.
            log("Token refresh failed: \(error)")
            return stored.token
        }
    }

    @discardableResult
    private func refresh(_ stored: StoredToken) async throws -> String {
        let grant = try await client.refresh(token: stored.token)
        try store.save(StoredToken(token: grant.token, expiresAt: grant.expiresAt))
        return grant.token
    }

    private func askApp(unlessReplaced rejected: String?) async throws -> String {
        if let rejected, let stored = store.load(), stored.token != rejected {
            return stored.token
        }
        guard let callback = renewCallback(), let token = await callback(), !token.isEmpty else {
            throw VitadelHealthError.tokenExpired
        }
        try store.save(StoredToken(token: token, expiresAt: nil))
        do {
            return try await refresh(StoredToken(token: token, expiresAt: nil))
        } catch VitadelHealthError.tokenExpired {
            store.clear()
            throw VitadelHealthError.tokenExpired
        } catch {
            log("Renewed token kept without an expiry date: \(error)")
            return token
        }
    }
}
