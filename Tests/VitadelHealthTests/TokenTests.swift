import XCTest
@testable import VitadelHealth

/// The token paths: connect, refresh under a week, expiry, refusal, disconnect.
final class TokenTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_773_342_000)
    private let day: TimeInterval = 86_400

    private func rig(expiresIn seconds: TimeInterval?, token: String = "tok") -> Rig {
        Rig(token: StoredToken(token: token, expiresAt: seconds.map { Date(timeIntervalSince1970: 1_773_342_000 + $0) }), now: now)
    }

    func testATokenWithMoreThanAWeekLeftIsUsedAsIs() async throws {
        let rig = rig(expiresIn: 8 * day)
        rig.network.reset(nil)
        let token = try await rig.tokens.validToken()
        XCTAssertEqual(token, "tok")
        XCTAssertTrue(rig.network.requests.isEmpty)
    }

    func testATokenWithUnderAWeekLeftIsRefreshedFirst() async throws {
        let rig = rig(expiresIn: 3 * day)
        let newExpiry = now.addingTimeInterval(30 * day)
        rig.network.reset { _ in (200, Reply.token("renewed", expiresAt: newExpiry)) }

        let token = try await rig.tokens.validToken()

        XCTAssertEqual(token, "renewed")
        XCTAssertEqual(rig.network.requests.map(\.path), ["/api/v1/sdk/token/refresh"])
        XCTAssertEqual(rig.network.requests.first?.authorization, "Bearer tok")
        XCTAssertEqual(rig.tokenStore.load()?.token, "renewed")
        XCTAssertEqual(try XCTUnwrap(rig.tokenStore.load()?.expiresAt).timeIntervalSince1970, newExpiry.timeIntervalSince1970, accuracy: 0.01)
    }

    func testAFailedRefreshDoesNotBlockATokenThatStillLives() async throws {
        let rig = rig(expiresIn: 3 * day)
        rig.network.reset { _ in (503, Data()) }
        let token = try await rig.tokens.validToken()
        XCTAssertEqual(token, "tok")
        rig.network.reset { _ in throw urlError(.notConnectedToInternet) }
        let offline = try await rig.tokens.validToken()
        XCTAssertEqual(offline, "tok")
    }

    func testAnExpiredTokenAsksTheAppAndNeverTriesTheServerWithTheDeadOne() async throws {
        let rig = rig(expiresIn: -60)
        rig.replacement.value = "fresh"
        rig.network.reset { _ in (200, Reply.token("fresh", expiresAt: Date(timeIntervalSince1970: 1_800_000_000))) }

        let token = try await rig.tokens.validToken()

        XCTAssertEqual(token, "fresh")
        XCTAssertEqual(rig.callbackCalls.value, 1)
        XCTAssertEqual(rig.network.requests.map(\.authorization), ["Bearer fresh"])
    }

    func testAnExpiredTokenWithNoNewOneThrowsTokenExpired() async {
        let rig = rig(expiresIn: -60)
        rig.replacement.value = nil
        rig.network.reset(nil)
        do {
            _ = try await rig.tokens.validToken()
            XCTFail("expected tokenExpired")
        } catch {
            XCTAssertEqual(error as? VitadelHealthError, .tokenExpired)
        }
        XCTAssertTrue(rig.network.requests.isEmpty)
    }

    func testTwoCallsAtOnceAskTheAppOnce() async throws {
        let rig = rig(expiresIn: -60)
        rig.replacement.value = "fresh"
        rig.network.reset { _ in (200, Reply.token("fresh", expiresAt: Date(timeIntervalSince1970: 1_800_000_000))) }
        async let first = rig.tokens.validToken()
        async let second = rig.tokens.validToken()
        let tokens = try await [first, second]
        XCTAssertEqual(tokens, ["fresh", "fresh"])
        XCTAssertEqual(rig.callbackCalls.value, 1)
    }

    // MARK: - Connect and disconnect

    func testConnectStoresTheTokenAndLearnsWhenItExpires() async throws {
        let rig = Rig(token: nil, now: now)
        let expiry = now.addingTimeInterval(30 * day)
        rig.network.reset { _ in (200, Reply.token("from-server", expiresAt: expiry)) }

        try await rig.tokens.connect(token: "minted")

        XCTAssertTrue(rig.tokens.isConnected)
        XCTAssertEqual(rig.network.requests.first?.authorization, "Bearer minted")
        XCTAssertEqual(rig.tokenStore.load()?.token, "from-server")
        XCTAssertNotNil(rig.tokenStore.load()?.expiresAt)
    }

    func testConnectKeepsTheTokenWhenOffline() async throws {
        let rig = Rig(token: nil, now: now)
        rig.network.reset { _ in throw urlError(.notConnectedToInternet) }
        try await rig.tokens.connect(token: "minted")
        XCTAssertEqual(rig.tokenStore.load(), StoredToken(token: "minted", expiresAt: nil))

        // The first call that needs a token then asks the server for the expiry.
        rig.network.reset { _ in (200, Reply.token("later", expiresAt: Date(timeIntervalSince1970: 1_800_000_000))) }
        let token = try await rig.tokens.validToken()
        XCTAssertEqual(token, "later")
    }

    func testConnectRefusesATokenTheServerRefuses() async {
        let rig = Rig(token: nil, now: now)
        rig.network.reset { _ in (401, Reply.error("invalid_token")) }
        do {
            try await rig.tokens.connect(token: "bad")
            XCTFail("expected tokenExpired")
        } catch {
            XCTAssertEqual(error as? VitadelHealthError, .tokenExpired)
        }
        XCTAssertFalse(rig.tokens.isConnected)
    }

    func testDisconnectEndsTheServerSessionAndForgetsTheTokenEvenIfTheCallFails() async throws {
        let rig = rig(expiresIn: 20 * day)
        rig.network.reset { _ in throw urlError(.notConnectedToInternet) }
        await rig.tokens.disconnect()
        XCTAssertEqual(rig.network.requests.map { "\($0.method) \($0.path)" }, ["DELETE /api/v1/sdk/session"])
        XCTAssertEqual(rig.network.requests.first?.authorization, "Bearer tok")
        XCTAssertFalse(rig.tokens.isConnected)
    }

    func testKeychainKeepsAndForgetsTheToken() throws {
        let store = KeychainTokenStore(service: "com.vitadel.health.tests.\(UUID().uuidString)")
        defer { store.clear() }
        XCTAssertNil(store.load())
        let token = StoredToken(token: "abc", expiresAt: Date(timeIntervalSince1970: 1_800_000_000))
        do {
            try store.save(token)
        } catch VitadelHealthError.unexpected(let message) where message.contains("-34018") {
            // A test bundle with no host app has no Keychain entitlement. An app does.
            throw XCTSkip("The Keychain needs an app host: \(message)")
        }
        try store.save(StoredToken(token: "abc2", expiresAt: nil))
        XCTAssertEqual(store.load(), StoredToken(token: "abc2", expiresAt: nil))
        store.clear()
        XCTAssertNil(store.load())
    }
}
