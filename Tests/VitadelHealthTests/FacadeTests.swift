import HealthKit
import XCTest
@testable import VitadelHealth

/// The public object a developer holds: connect, status, sign-out, user switch.
final class FacadeTests: XCTestCase {
    private func makeHealth(root: URL, tokenStore: MemoryTokenStore = MemoryTokenStore()) -> VitadelHealth {
        VitadelHealth(
            tokenStore: tokenStore,
            session: StubNetwork.shared.session(),
            rootDirectory: root,
            makeSource: { _ in FakeHealthSource() },
            store: HKHealthStore()
        )
    }

    private static func grant(_ user: String) -> Data {
        Reply.tokens(access: "a-\(user)", refresh: "r-\(user)", accessExpiresAt: Date().addingTimeInterval(86_400), user: user)
    }

    func testConnectStatusAndDisconnect() async throws {
        let root = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let health = makeHealth(root: root)
        health.configure(baseURL: URL(string: "https://staging.test")!)
        StubNetwork.shared.reset { request in
            request.path == Path.refresh ? (200, FacadeTests.grant("u_1")) : (204, Data())
        }

        XCTAssertEqual(health.status, VitadelHealthStatus(isConnected: false, lastSyncAt: nil, pendingUploads: 0))
        do {
            _ = try await health.sync()
            XCTFail("expected notConnected")
        } catch {
            XCTAssertEqual(error as? VitadelHealthError, .notConnected)
        }

        try await health.connect(token: "minted")
        XCTAssertTrue(health.status.isConnected)

        health.onTokenExpired = { "again" }
        let renewed = await health.onTokenExpired?()
        XCTAssertEqual(renewed, "again")

        await health.disconnect()
        XCTAssertEqual(health.status, VitadelHealthStatus(isConnected: false, lastSyncAt: nil, pendingUploads: 0))
        XCTAssertEqual(StubNetwork.shared.requests.map(\.path), [Path.refresh, Path.revoke])
    }

    func testConnectingAsAnotherPersonClearsTheFirstPersonsQueueAndSyncState() async throws {
        let root = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let tokenStore = MemoryTokenStore()
        let health = makeHealth(root: root, tokenStore: tokenStore)
        let queue = UploadQueue(directory: root.appendingPathComponent("Queue"))
        let state = StateStore(directory: root.appendingPathComponent("State"))
        StubNetwork.shared.reset { request in
            request.path == Path.refresh
                ? (200, FacadeTests.grant((try? JSONSerialization.jsonObject(with: request.body) as? [String: Any])?["refreshToken"] as? String == "second" ? "u_2" : "u_1"))
                : (204, Data())
        }

        try await health.connect(token: "first")
        try queue.enqueue(Data("first person's data".utf8), windowKey: "2026-03-01-to-2026-03-05")
        try state.update { $0.syncedThrough = Date(); $0.kinds = [.steps] }
        XCTAssertEqual(health.status.pendingUploads, 1)

        // The same person connecting again keeps everything.
        try await health.connect(token: "first")
        XCTAssertEqual(health.status.pendingUploads, 1)
        XCTAssertNotNil(StateStore(directory: root.appendingPathComponent("State")).state.syncedThrough)

        try await health.connect(token: "second")
        XCTAssertEqual(health.status.pendingUploads, 0)
        XCTAssertNil(StateStore(directory: root.appendingPathComponent("State")).state.syncedThrough)
        XCTAssertNil(StateStore(directory: root.appendingPathComponent("State")).state.kinds)
        XCTAssertEqual(tokenStore.load()?.externalUserId, "u_2")
    }
}
