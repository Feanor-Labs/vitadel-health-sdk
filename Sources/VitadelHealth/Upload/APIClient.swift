import Foundation

/// The calls the package makes to Vitadel. Each one throws `VitadelHealthError`:
/// 401 is `.tokenExpired`, 402 is `.planFull`, a lost connection is `.noNetwork`, and any
/// other refusal is `.serverRefused` with the server's `code`.
struct APIClient: Sendable {
    /// What `POST /api/sdk/token/refresh` answers.
    struct Grant: Equatable, Sendable {
        let accessToken: String
        let refreshToken: String
        let accessExpiresAt: Date
        let refreshExpiresAt: Date
        let externalUserId: String?
    }

    let session: URLSession
    let baseURL: @Sendable () -> URL

    // MARK: - Calls

    /// `POST /api/sdk/health/apple-health`, with the access token.
    func uploadAppleHealth(body: Data, accessToken: String) async throws {
        _ = try await send("POST", "/api/sdk/health/apple-health", bearer: accessToken, body: body)
    }

    /// `POST /api/sdk/token/refresh`. Trades a refresh token for a new pair. The old refresh
    /// token stops working, so the caller must store the answer before it does anything else.
    func exchange(refreshToken: String) async throws -> Grant {
        let request = try JSONSerialization.data(withJSONObject: [
            "refreshToken": refreshToken,
            "accessTtlMinutes": 1_440,
            "refreshTtlDays": 180,
        ])
        let data = try await send("POST", "/api/sdk/token/refresh", bearer: nil, body: request)
        struct Response: Decodable {
            struct Token: Decodable {
                let accessToken: String
                let refreshToken: String
                let accessExpiresAt: String
                let refreshExpiresAt: String
            }
            struct Subject: Decodable { let externalUserId: String? }
            let token: Token
            let subject: Subject?
        }
        guard let response = try? JSONDecoder().decode(Response.self, from: data),
              let access = Self.parseDate(response.token.accessExpiresAt),
              let refresh = Self.parseDate(response.token.refreshExpiresAt) else {
            throw VitadelHealthError.unexpected("The token answer was not in the documented shape.")
        }
        return Grant(
            accessToken: response.token.accessToken,
            refreshToken: response.token.refreshToken,
            accessExpiresAt: access,
            refreshExpiresAt: refresh,
            externalUserId: response.subject?.externalUserId
        )
    }

    /// `POST /api/sdk/token/revoke`. Ends the session.
    func revoke(refreshToken: String) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["refreshToken": refreshToken])
        _ = try await send("POST", "/api/sdk/token/revoke", bearer: nil, body: body)
    }

    // MARK: - Request

    private func send(_ method: String, _ path: String, bearer: String?, body: Data) async throws -> Data {
        var request = URLRequest(url: baseURL().appendingPathComponent(path))
        request.httpMethod = method
        request.timeoutInterval = 60
        if let bearer { request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization") }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch is URLError {
            throw VitadelHealthError.noNetwork
        }

        guard let http = response as? HTTPURLResponse else {
            throw VitadelHealthError.unexpected("The server did not answer over HTTP.")
        }
        switch http.statusCode {
        case 200..<300: return data
        case 401: throw VitadelHealthError.tokenExpired
        case 402: throw VitadelHealthError.planFull
        default: throw VitadelHealthError.serverRefused(status: http.statusCode, code: Self.errorCode(in: data))
        }
    }

    private static func errorCode(in data: Data) -> String? {
        struct Envelope: Decodable { let code: String? }
        return (try? JSONDecoder().decode(Envelope.self, from: data))?.code
    }

    private static func parseDate(_ text: String) -> Date? {
        let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        if let date = try? Date(text, strategy: fractional) { return date }
        return try? Date(text, strategy: .iso8601)
    }
}
