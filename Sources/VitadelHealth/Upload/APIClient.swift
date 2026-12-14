import Foundation

/// The three calls the package makes to Vitadel. Each one throws `VitadelHealthError`:
/// 401 is `.tokenExpired`, 402 is `.planFull`, a lost connection is `.noNetwork`, and any
/// other refusal is `.serverRefused` with the server's `code`.
struct APIClient: Sendable {
    struct TokenGrant: Equatable, Sendable {
        let token: String
        let expiresAt: Date
    }

    let session: URLSession
    let baseURL: @Sendable () -> URL

    // MARK: - Calls

    /// `POST /api/v1/sdk/apple-health`
    func uploadAppleHealth(body: Data, token: String) async throws -> UploadAccepted? {
        let data = try await send("POST", "/api/v1/sdk/apple-health", token: token, body: body)
        return try? JSONDecoder().decode(UploadAccepted.self, from: data)
    }

    /// `POST /api/v1/sdk/token/refresh`
    func refresh(token: String) async throws -> TokenGrant {
        let data = try await send("POST", "/api/v1/sdk/token/refresh", token: token, body: nil)
        struct Response: Decodable {
            let token: String
            let expiresAt: String
        }
        guard let response = try? JSONDecoder().decode(Response.self, from: data),
              let expiresAt = Self.parseDate(response.expiresAt) else {
            throw VitadelHealthError.unexpected("The token refresh answer was not in the documented shape.")
        }
        return TokenGrant(token: response.token, expiresAt: expiresAt)
    }

    /// `DELETE /api/v1/sdk/session`
    func deleteSession(token: String) async throws {
        _ = try await send("DELETE", "/api/v1/sdk/session", token: token, body: nil)
    }

    // MARK: - Request

    private func send(_ method: String, _ path: String, token: String, body: Data?) async throws -> Data {
        var request = URLRequest(url: baseURL().appendingPathComponent(path))
        request.httpMethod = method
        request.timeoutInterval = 60
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }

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
