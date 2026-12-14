import Foundation
import XCTest
@testable import VitadelHealth

final class Box<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
    func mutate<T>(_ change: (inout Value) -> T) -> T { lock.withLock { change(&stored) } }
}

/// The package's parts wired to a stub network, a fake Health source, a temporary folder and a clock.
final class Rig: @unchecked Sendable {
    static let baseURL = URL(string: "https://api.test")!

    let root: URL
    let tokenStore: MemoryTokenStore
    let source = FakeHealthSource()
    let network = StubNetwork.shared
    let clock: Box<Date>
    let replacement = Box<String?>(nil)
    let callbackCalls = Box(0)
    let queue: UploadQueue
    let state: StateStore
    let tokens: TokenManager
    let engine: SyncEngine

    init(
        root: URL = makeTemporaryDirectory(),
        token: StoredSession? = Rig.session(),
        now: Date = Rig.defaultNow
    ) {
        self.root = root
        clock = Box(now)
        tokenStore = MemoryTokenStore(token)
        let queue = UploadQueue(directory: root.appendingPathComponent("Queue"))
        let state = StateStore(directory: root.appendingPathComponent("State"))
        self.queue = queue
        self.state = state
        let client = APIClient(session: StubNetwork.shared.session(), baseURL: { Rig.baseURL })
        let clock = self.clock
        let replacement = self.replacement
        let callbackCalls = self.callbackCalls
        tokens = TokenManager(
            store: tokenStore,
            client: client,
            renewCallback: {
                { @Sendable in
                    callbackCalls.mutate { $0 += 1 }
                    return replacement.value
                }
            },
            userChanged: {
                queue.purge()
                state.purge()
            },
            now: { clock.value },
            log: { _ in }
        )
        engine = SyncEngine(
            source: source,
            tokens: tokens,
            client: client,
            queue: queue,
            state: state,
            calendar: { TestCalendar.losAngeles },
            now: { clock.value },
            log: { _ in }
        )
        source.fillEveryDay = [.steps: 1_000]
    }

    /// A session whose access token has `accessLeft` seconds at the rig's default clock.
    static func session(
        access: String = "access", refresh: String = "refresh",
        accessLeft: TimeInterval = 12 * 3600, user: String? = "u_1"
    ) -> StoredSession {
        StoredSession(
            accessToken: access, refreshToken: refresh,
            accessExpiresAt: Rig.defaultNow.addingTimeInterval(accessLeft),
            refreshExpiresAt: Rig.defaultNow.addingTimeInterval(100 * 86_400),
            externalUserId: user
        )
    }

    static let defaultNow = TestCalendar.losAngeles.moment(2026, 3, 12, 15)

    deinit { try? FileManager.default.removeItem(at: root) }

    /// Skips the 90-day backfill, so a test sends one small request.
    func markSyncedOneDayAgo() throws {
        let before = clock.value.addingTimeInterval(-86_400)
        try state.update { $0.syncedThrough = before }
    }

    func rows(in recorded: StubNetwork.Recorded) throws -> [[String: Any]] {
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: recorded.body) as? [String: Any])
        return try XCTUnwrap(object["dailyMetrics"] as? [[String: Any]])
    }

    func uploads() -> [StubNetwork.Recorded] {
        network.requests.filter { $0.path == Path.upload }
    }
}

func urlError(_ code: URLError.Code) -> URLError { URLError(code) }
