import SwiftUI
import VitadelHealth

// A whole app that uses the package. Add this file to an iOS app target that has the
// HealthKit capability, then replace `MyServer` with your own network code.

/// Your server. It calls Vitadel with your API key and returns the app user's SDK token.
/// Never put the API key in the app.
struct MyServer {
    func vitadelToken() async throws -> String {
        // GET https://your-server.example/vitadel-token  ->  { "token": "..." }
        throw URLError(.badURL)
    }
}

@main
struct VitadelHealthExampleApp: App {
    private let server = MyServer()

    init() {
        // Optional: VitadelHealth.shared.configure(baseURL: stagingURL, logger: { print($0) })
        VitadelHealth.shared.onTokenExpired = { [server] in try? await server.vitadelToken() }
        // Every launch. Does nothing until connected and asked.
        VitadelHealth.shared.enableBackgroundDelivery()
    }

    var body: some Scene {
        WindowGroup { ContentView(server: server) }
    }
}

struct ContentView: View {
    let server: MyServer
    @State private var status = VitadelHealth.shared.status
    @State private var message = ""
    @State private var isWorking = false

    var body: some View {
        Form {
            Section("Status") {
                LabeledContent("Connected", value: status.isConnected ? "Yes" : "No")
                LabeledContent("Last sync", value: status.lastSyncAt?.formatted() ?? "Never")
                LabeledContent("Waiting to send", value: "\(status.pendingUploads)")
            }
            Section {
                Button("Connect") { run { try await VitadelHealth.shared.connect(token: server.vitadelToken()) } }
                Button("Allow Health access") { run { try await VitadelHealth.shared.requestAuthorization() } }
                Button("Sync now") {
                    run {
                        let result = try await VitadelHealth.shared.sync()
                        message = "Sent \(result.days) days and \(result.sleepSessions) sleep sessions."
                    }
                }
                Button("Disconnect", role: .destructive) { run { await VitadelHealth.shared.disconnect() } }
            }
            .disabled(isWorking)
            if !message.isEmpty { Section { Text(message) } }
        }
    }

    private func run(_ work: @escaping () async throws -> Void) {
        isWorking = true
        message = ""
        Task {
            do { try await work() } catch { message = error.localizedDescription }
            status = VitadelHealth.shared.status
            isWorking = false
        }
    }
}
