import Foundation

/// Owns the session: trades the refresh token the developer's server hands over, keeps the access
/// token fresh, and asks the app for a new refresh token when the session is gone.
///
/// The server rotates the pair on every refresh and the old refresh token stops working. So each new
/// pair goes into the Keychain before anything else uses it.
actor TokenManager {
    /// Refresh when less than this is left on the access token.
    static let refreshWindow: TimeInterval = 60 * 60

    private let store: any TokenStoring
    private let client: APIClient
    private let renewCallback: @Sendable () -> (@Sendable () async -> String?)?
    private let userChanged: @Sendable () -> Void
    private let now: @Sendable () -> Date
    private let log: @Sendable (String) -> Void
    private var inFlight: Task<String, Error>?
    /// Counts how often a different person's session replaced the stored one.
    private(set) var userGeneration = 0

    init(
        store: any TokenStoring,
        client: APIClient,
        renewCallback: @escaping @Sendable () -> (@Sendable () async -> String?)?,
        userChanged: @escaping @Sendable () -> Void = {},
        now: @escaping @Sendable () -> Date = { Date() },
        log: @escaping @Sendable (String) -> Void
    ) {
        self.store = store
        self.client = client
        self.renewCallback = renewCallback
        self.userChanged = userChanged
        self.now = now
        self.log = log
    }

    nonisolated var isConnected: Bool { store.load() != nil }

    // MARK: - Connect and disconnect

    /// Trades the refresh token for a session and stores it. Throws `.tokenExpired` if the server
    /// refuses the token and `.noNetwork` if it cannot be reached; in both cases nothing is stored
    /// and the token is still good to try again. If the session belongs to another person than the
    /// stored one, `userChanged` runs before the new session is stored.
    func connect(refreshToken: String) async throws {
        guard !refreshToken.isEmpty else { throw VitadelHealthError.tokenExpired }
        try await trade(refreshToken)
    }

    /// Ends the session on the server, best effort, and forgets it.
    func disconnect() async {
        inFlight?.cancel()
        inFlight = nil
        if let stored = store.load() {
            do { try await client.revoke(refreshToken: stored.refreshToken) } catch {
                log("The server session was not ended: \(error)")
            }
        }
        store.clear()
    }

    // MARK: - Tokens for requests

    /// An access token that is good to send now. Refreshes when under an hour is left.
    func validToken() async throws -> String {
        try await singleFlight { try await self.resolveToken() }
    }

    /// The server refused the access token `rejected`. Refreshes once. A session the server no longer
    /// knows goes to the app for a new refresh token.
    func replacement(for rejected: String) async throws -> String {
        try await singleFlight { try await self.refreshAfterRefusal(of: rejected) }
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
        let timeLeft = stored.accessExpiresAt.timeIntervalSince(now())
        guard timeLeft < Self.refreshWindow else { return stored.accessToken }
        do {
            return try await trade(stored.refreshToken)
        } catch VitadelHealthError.tokenExpired {
            return try await askApp()
        } catch {
            // The access token may still have life: let the upload find out.
            if timeLeft > 0 { return stored.accessToken }
            throw error
        }
    }

    private func refreshAfterRefusal(of rejected: String) async throws -> String {
        guard let stored = store.load() else { throw VitadelHealthError.notConnected }
        if stored.accessToken != rejected { return stored.accessToken }
        do {
            return try await trade(stored.refreshToken)
        } catch VitadelHealthError.tokenExpired {
            return try await askApp()
        }
    }

    /// The refresh token is refused: the session is gone. Ask the app for a new one.
    private func askApp() async throws -> String {
        guard let callback = renewCallback(), let refreshToken = await callback(), !refreshToken.isEmpty else {
            throw VitadelHealthError.tokenExpired
        }
        return try await trade(refreshToken)
    }

    /// One refresh call. Stores the answer, then returns the new access token.
    @discardableResult
    private func trade(_ refreshToken: String) async throws -> String {
        let grant = try await client.exchange(refreshToken: refreshToken)
        let previous = store.load()?.externalUserId
        let next = grant.externalUserId ?? previous
        if let previous, let next, previous != next {
            userGeneration += 1
            userChanged()
        }
        try store.save(StoredSession(
            accessToken: grant.accessToken,
            refreshToken: grant.refreshToken,
            accessExpiresAt: grant.accessExpiresAt,
            refreshExpiresAt: grant.refreshExpiresAt,
            externalUserId: next
        ))
        return grant.accessToken
    }
}
