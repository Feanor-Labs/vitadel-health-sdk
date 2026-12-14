import Foundation

/// What can go wrong. Every public async call throws one of these.
public enum VitadelHealthError: Error, Equatable, Sendable {
    /// `connect(token:)` has not run, or `disconnect()` has.
    case notConnected
    /// The token expired or the server refused it, and `onTokenExpired` gave back no new one.
    case tokenExpired
    /// This device has no Health data (an iPad without Health, for example).
    case healthDataUnavailable
    /// The person has not seen the Health permission sheet yet. Call `requestAuthorization()`.
    case accessNotRequested
    /// The request never reached the server. The data waits in the file queue and goes out on the next sync.
    case noNetwork
    /// The application's plan has no room for this user (HTTP 402). The data stays queued.
    case planFull
    /// The server answered with an error. `code` is the server's `code` field, when it sent one.
    case serverRefused(status: Int, code: String?)
    /// Something else failed, such as a file write or a Health query.
    case unexpected(String)
}

extension VitadelHealthError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .notConnected:
            return "Vitadel Health is not connected. Call connect(token:) first."
        case .tokenExpired:
            return "The Vitadel token expired and the app did not supply a new one."
        case .healthDataUnavailable:
            return "Health data is not available on this device."
        case .accessNotRequested:
            return "The person has not been asked for Health access yet."
        case .noNetwork:
            return "No network. The data is queued and will go out on the next sync."
        case .planFull:
            return "The application's Vitadel plan has no room for this user."
        case let .serverRefused(status, code):
            return "Vitadel refused the request (HTTP \(status)\(code.map { ", \($0)" } ?? ""))."
        case let .unexpected(message):
            return message
        }
    }
}
