import Foundation
import HealthKit
import os

/// Sends the Apple Health data of your app's users to the Vitadel Data API.
///
/// Use `VitadelHealth.shared`. The package has no UI. It reads Health only after the person
/// grants access, and only the kinds you ask for.
public final class VitadelHealth: Sendable {
    public static let shared = VitadelHealth()

    /// Called when the token has expired or the server refused it. Return a new token from your
    /// server, or nil when you have none. Nil makes the call that needed a token throw
    /// `VitadelHealthError.tokenExpired`; the queued data stays and goes out after a new token arrives.
    public var onTokenExpired: (@Sendable () async -> String?)? {
        get { settings.withLock { $0.onTokenExpired } }
        set { settings.withLock { $0.onTokenExpired = newValue } }
    }

    /// Where the package stands now: connected or not, the last accepted upload, queued requests.
    public var status: VitadelHealthStatus {
        let state = stateStore.state
        return VitadelHealthStatus(
            isConnected: tokens.isConnected,
            lastSyncAt: state.lastUploadAt,
            pendingUploads: queue.count
        )
    }

    // MARK: - Setup

    /// Optional. Call once at launch, before anything else, to point the package at a staging
    /// server or to receive its log lines.
    public func configure(
        baseURL: URL? = nil,
        logger: (@Sendable (String) -> Void)? = nil
    ) {
        settings.withLock {
            $0.baseURL = baseURL ?? VitadelHealth.productionURL
            $0.logger = logger
        }
    }

    /// Stores the token your server got from Vitadel and links this device to the user.
    /// Throws `.tokenExpired` if Vitadel refuses the token. Call it once after sign-in, not at every launch.
    public func connect(token: String) async throws {
        try await tokens.connect(token: token)
        restartBackgroundDeliveryIfRequested()
    }

    /// Shows the Health permission sheet for the kinds you ask for. All kinds by default.
    /// The sheet shows once. The person can change the answer in Settings.
    public func requestAuthorization(_ kinds: Set<HealthDataKind> = .all) async throws {
        try await engine.requestAuthorization(kinds)
        restartBackgroundDeliveryIfRequested()
    }

    // MARK: - Sync

    /// Reads Health and sends it. The first run sends the last 90 days, in several requests.
    /// Later runs send the days since the last sync, and always the last few days.
    /// Requests that cannot go out wait in a file queue and go out on the next sync.
    @discardableResult
    public func sync() async throws -> SyncResult {
        try await engine.sync()
    }

    /// Wakes the app when Health data changes and sends it. Call it at every launch,
    /// in `application(_:didFinishLaunchingWithOptions:)` or the app's `init`.
    /// Does nothing until the package is connected. Connecting and asking for access start it.
    public func enableBackgroundDelivery() {
        settings.withLock { $0.backgroundDeliveryRequested = true }
        restartBackgroundDeliveryIfRequested()
    }

    /// Ends the session on the server, deletes the token, the queue and the sync state from this device,
    /// and stops background delivery. Call it when the person signs out.
    public func disconnect() async {
        settings.withLock { $0.backgroundDeliveryRequested = false }
        await background.stop()
        await engine.cancelAndWait()
        await tokens.disconnect()
        queue.purge()
        stateStore.purge()
        anchors.purge()
    }

    // MARK: - Internals

    static let productionURL = URL(string: "https://app.vitadel.com")!

    private struct Settings {
        var baseURL = VitadelHealth.productionURL
        var logger: (@Sendable (String) -> Void)?
        var onTokenExpired: (@Sendable () async -> String?)?
        var backgroundDeliveryRequested = false
    }

    private let settings: OSAllocatedUnfairLock<Settings>
    private let tokens: TokenManager
    private let engine: SyncEngine
    private let background: BackgroundDelivery
    private let queue: UploadQueue
    private let stateStore: StateStore
    private let anchors: AnchorStore
    private let source: any HealthDataSource

    convenience init() {
        self.init(
            tokenStore: KeychainTokenStore(),
            session: URLSession(configuration: .ephemeral),
            rootDirectory: Files.rootDirectory(),
            makeSource: { anchors in HealthKitDataSource(anchors: anchors) },
            store: HKHealthStore()
        )
    }

    /// The seam the tests use: a token store, a session and a Health source of their own.
    init(
        tokenStore: any TokenStoring,
        session: URLSession,
        rootDirectory: URL,
        makeSource: (AnchorStore) -> any HealthDataSource,
        store: HKHealthStore
    ) {
        let settings = OSAllocatedUnfairLock(initialState: Settings())
        self.settings = settings
        let log: @Sendable (String) -> Void = { message in
            settings.withLock { $0.logger }?("VitadelHealth: " + message)
        }
        let client = APIClient(session: session, baseURL: { settings.withLock { $0.baseURL } })
        let queue = UploadQueue(directory: rootDirectory.appendingPathComponent("Queue", isDirectory: true))
        let stateStore = StateStore(directory: rootDirectory.appendingPathComponent("State", isDirectory: true))
        let anchors = AnchorStore(directory: rootDirectory.appendingPathComponent("Anchors", isDirectory: true))
        let source = makeSource(anchors)
        let tokens = TokenManager(
            store: tokenStore,
            client: client,
            renewCallback: { settings.withLock { $0.onTokenExpired } },
            log: log
        )
        let engine = SyncEngine(
            source: source,
            tokens: tokens,
            client: client,
            queue: queue,
            state: stateStore,
            log: log
        )
        self.tokens = tokens
        self.engine = engine
        self.queue = queue
        self.stateStore = stateStore
        self.anchors = anchors
        self.source = source
        self.background = BackgroundDelivery(store: store, engine: engine, log: log)
    }

    /// Observer queries need a connected package and an asked permission. Asking happens later
    /// than launch, so connect and requestAuthorization try again.
    private func restartBackgroundDeliveryIfRequested() {
        guard settings.withLock({ $0.backgroundDeliveryRequested }),
              tokens.isConnected,
              source.isAvailable else { return }
        let kinds = stateStore.state.kinds ?? .all
        Task { [background] in await background.start(kinds: kinds) }
    }
}
