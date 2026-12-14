import HealthKit
import XCTest
@testable import VitadelHealth

/// The public object a developer holds: connect, status, disconnect.
final class FacadeTests: XCTestCase {
    func testConnectStatusAndDisconnect() async throws {
        let root = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = FakeHealthSource()
        let tokenStore = MemoryTokenStore()
        let health = VitadelHealth(
            tokenStore: tokenStore,
            session: StubNetwork.shared.session(),
            rootDirectory: root,
            makeSource: { _ in source },
            store: HKHealthStore()
        )
        health.configure(baseURL: URL(string: "https://staging.test")!)
        StubNetwork.shared.reset { request in
            request.method == "POST"
                ? (200, Reply.token("tok", expiresAt: Date().addingTimeInterval(30 * 86_400)))
                : (204, Data())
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
        XCTAssertEqual(
            StubNetwork.shared.requests.map { "\($0.method) \($0.path)" },
            ["POST /api/v1/sdk/token/refresh", "DELETE /api/v1/sdk/session"]
        )
    }

    func testOnlyNetworkAndServerFaultsAreWorthRetryingInTheBackground() {
        XCTAssertTrue(BackgroundDelivery.worthRetrying(.noNetwork))
        XCTAssertTrue(BackgroundDelivery.worthRetrying(.serverRefused(status: 503, code: nil)))
        XCTAssertTrue(BackgroundDelivery.worthRetrying(.serverRefused(status: 429, code: "rate_limited")))
        XCTAssertFalse(BackgroundDelivery.worthRetrying(.serverRefused(status: 422, code: nil)))
        XCTAssertFalse(BackgroundDelivery.worthRetrying(.planFull))
        XCTAssertFalse(BackgroundDelivery.worthRetrying(.tokenExpired))
        XCTAssertFalse(BackgroundDelivery.worthRetrying(.accessNotRequested))
    }
}
