import XCTest
@testable import VitadelHealth

/// The session paths: connect, refresh under an hour, refusal, a lost session, a user switch, sign-out.
private func fresh(_ access: String = "access2", refresh: String = "refresh2", user: String? = "u_1") -> Data {
    Reply.tokens(access: access, refresh: refresh, accessExpiresAt: Rig.defaultNow.addingTimeInterval(24 * 3_600), user: user)
}

final class TokenTests: XCTestCase {
    private let now = Rig.defaultNow
    private let hour: TimeInterval = 3_600

    func testAnAccessTokenWithMoreThanAnHourLeftIsUsedAsIs() async throws {
        let rig = Rig(token: Rig.session(accessLeft: 2 * hour))
        rig.network.reset(nil)
        let token = try await rig.tokens.validToken()
        XCTAssertEqual(token, "access")
        XCTAssertTrue(rig.network.requests.isEmpty)
    }

    func testAnAccessTokenWithUnderAnHourLeftIsRefreshedAndTheNewPairIsStored() async throws {
        let rig = Rig(token: Rig.session(accessLeft: 30 * 60))
        rig.network.reset { _ in (200, fresh()) }

        let token = try await rig.tokens.validToken()

        XCTAssertEqual(token, "access2")
        XCTAssertEqual(rig.network.requests.map(\.path), [Path.refresh])
        XCTAssertNil(rig.network.requests.first?.authorization)
        let stored = try XCTUnwrap(rig.tokenStore.load())
        XCTAssertEqual(stored.refreshToken, "refresh2")
        XCTAssertEqual(stored.accessExpiresAt.timeIntervalSince1970, now.addingTimeInterval(24 * hour).timeIntervalSince1970, accuracy: 0.01)
        XCTAssertEqual(stored.externalUserId, "u_1")
    }

    func testAFailedRefreshDoesNotBlockAnAccessTokenThatStillLives() async throws {
        let rig = Rig(token: Rig.session(accessLeft: 30 * 60))
        rig.network.reset { _ in (503, Data()) }
        let first = try await rig.tokens.validToken()
        XCTAssertEqual(first, "access")
        rig.network.reset { _ in throw urlError(.notConnectedToInternet) }
        let second = try await rig.tokens.validToken()
        XCTAssertEqual(second, "access")
    }

    func testAnExpiredAccessTokenWithNoNetworkThrowsNoNetwork() async {
        let rig = Rig(token: Rig.session(accessLeft: -60))
        rig.network.reset { _ in throw urlError(.notConnectedToInternet) }
        do {
            _ = try await rig.tokens.validToken()
            XCTFail("expected noNetwork")
        } catch {
            XCTAssertEqual(error as? VitadelHealthError, .noNetwork)
        }
        XCTAssertEqual(rig.callbackCalls.value, 0)
    }

    func testARefusedRefreshTokenAsksTheAppForANewOne() async throws {
        let rig = Rig(token: Rig.session(accessLeft: -60))
        rig.replacement.value = "minted"
        rig.network.reset { request in
            let sent = (try? JSONSerialization.jsonObject(with: request.body) as? [String: Any])?["refreshToken"] as? String
            return sent == "refresh" ? (401, Reply.error("refresh_token_expired")) : (200, fresh("access9", refresh: "refresh9"))
        }

        let token = try await rig.tokens.validToken()

        XCTAssertEqual(token, "access9")
        XCTAssertEqual(rig.callbackCalls.value, 1)
        XCTAssertEqual(rig.tokenStore.load()?.refreshToken, "refresh9")
    }

    func testNoNewTokenThrowsTokenExpiredAndKeepsTheStoredSession() async {
        let rig = Rig(token: Rig.session(accessLeft: -60))
        rig.replacement.value = nil
        rig.network.reset { _ in (401, Reply.error("invalid_refresh_token")) }
        do {
            _ = try await rig.tokens.validToken()
            XCTFail("expected tokenExpired")
        } catch {
            XCTAssertEqual(error as? VitadelHealthError, .tokenExpired)
        }
        XCTAssertTrue(rig.tokens.isConnected)
    }

    func testTwoCallsAtOnceRefreshOnce() async throws {
        let rig = Rig(token: Rig.session(accessLeft: -60))
        rig.network.reset { _ in (200, fresh()) }
        async let first = rig.tokens.validToken()
        async let second = rig.tokens.validToken()
        let tokens = try await [first, second]
        XCTAssertEqual(tokens, ["access2", "access2"])
        XCTAssertEqual(rig.network.requests.count, 1)
    }

    // MARK: - Connect and disconnect

    func testConnectTradesTheTokenAndStoresBothTokensAndTheUser() async throws {
        let rig = Rig(token: nil)
        rig.network.reset { _ in (200, fresh("a1", refresh: "r1", user: "u_77")) }

        try await rig.tokens.connect(refreshToken: "minted")

        XCTAssertEqual(rig.network.requests.map(\.path), [Path.refresh])
        XCTAssertNil(rig.network.requests.first?.authorization)
        let stored = try XCTUnwrap(rig.tokenStore.load())
        XCTAssertEqual([stored.accessToken, stored.refreshToken, stored.externalUserId], ["a1", "r1", "u_77"])
    }

    func testConnectStoresNothingWhenTheTokenIsRefusedOrTheNetworkIsDown() async {
        let rig = Rig(token: nil)
        rig.network.reset { _ in (401, Reply.error("invalid_refresh_token")) }
        do {
            try await rig.tokens.connect(refreshToken: "bad")
            XCTFail("expected tokenExpired")
        } catch {
            XCTAssertEqual(error as? VitadelHealthError, .tokenExpired)
        }
        rig.network.reset { _ in throw urlError(.notConnectedToInternet) }
        do {
            try await rig.tokens.connect(refreshToken: "good")
            XCTFail("expected noNetwork")
        } catch {
            XCTAssertEqual(error as? VitadelHealthError, .noNetwork)
        }
        XCTAssertFalse(rig.tokens.isConnected)
    }

    func testAnotherPersonsSessionClearsTheFirstPersonsFilesBeforeItIsStored() async throws {
        let rig = Rig(token: Rig.session(accessLeft: -60, user: "u_1"))
        try rig.markSyncedOneDayAgo()
        try rig.queue.enqueue(Data("x".utf8), windowKey: "2026-03-01-to-2026-03-05")
        rig.network.reset { _ in (200, fresh("a2", refresh: "r2", user: "u_2")) }

        try await rig.tokens.connect(refreshToken: "minted")

        XCTAssertEqual(rig.queue.count, 0)
        XCTAssertNil(rig.state.state.syncedThrough)
        XCTAssertEqual(rig.tokenStore.load()?.externalUserId, "u_2")
    }

    func testTheSamePersonKeepsTheirFiles() async throws {
        let rig = Rig(token: Rig.session(accessLeft: -60, user: "u_1"))
        try rig.markSyncedOneDayAgo()
        try rig.queue.enqueue(Data("x".utf8), windowKey: "2026-03-01-to-2026-03-05")
        rig.network.reset { _ in (200, fresh(user: "u_1")) }
        try await rig.tokens.connect(refreshToken: "minted")
        XCTAssertEqual(rig.queue.count, 1)
        XCTAssertNotNil(rig.state.state.syncedThrough)
    }

    func testSignOutRevokesTheRefreshTokenAndForgetsTheSessionEvenIfTheCallFails() async throws {
        let rig = Rig()
        rig.network.reset { _ in throw urlError(.notConnectedToInternet) }
        await rig.tokens.disconnect()
        let request = try XCTUnwrap(rig.network.requests.first)
        XCTAssertEqual(rig.network.requests.count, 1)
        XCTAssertEqual(request.path, Path.revoke)
        XCTAssertEqual((try JSONSerialization.jsonObject(with: request.body) as? [String: Any])?["refreshToken"] as? String, "refresh")
        XCTAssertFalse(rig.tokens.isConnected)
    }

    func testKeychainKeepsAndForgetsTheSession() throws {
        let store = KeychainTokenStore(service: "com.vitadel.health.tests.\(UUID().uuidString)")
        defer { store.clear() }
        XCTAssertNil(store.load())
        let session = Rig.session()
        do {
            try store.save(session)
        } catch VitadelHealthError.unexpected(let message) where message.contains("-34018") {
            // A test bundle with no host app has no Keychain entitlement. An app does.
            throw XCTSkip("The Keychain needs an app host: \(message)")
        }
        var next = session
        next.refreshToken = "other"
        try store.save(next)
        XCTAssertEqual(store.load(), next)
        store.clear()
        XCTAssertNil(store.load())
    }
}
