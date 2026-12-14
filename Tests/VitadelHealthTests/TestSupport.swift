import Foundation
import XCTest
@testable import VitadelHealth

// MARK: - Dates

enum TestCalendar {
    static func make(_ zone: String) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: zone)!
        return calendar
    }

    static let losAngeles = make("America/Los_Angeles")
    static let auckland = make("Pacific/Auckland")
    static let utc = make("UTC")
}

extension Calendar {
    func moment(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0) -> Date {
        date(from: DateComponents(
            timeZone: timeZone, year: year, month: month, day: day, hour: hour, minute: minute
        ))!
    }
}

// MARK: - A Health source with known samples

final class FakeHealthSource: HealthDataSource, @unchecked Sendable {
    var isAvailable = true
    var needsAuthorization = false
    var sleep: [SleepSegment] = []
    var hrv: [HRVAggregate.Sample] = []
    var restingHeartRate: [(date: Date, value: Double)] = []
    var vo2Max: Double?
    var vo2Requests: [Date] = []
    /// Day buckets by metric. Use `fillEveryDay` for a total on each day of any range.
    var buckets: [CumulativeMetric: [DailyValue]] = [:]
    var fillEveryDay: [CumulativeMetric: Double] = [:]
    var vitals: [VitalMetric: [VitalSample]] = [:]
    var calendar = TestCalendar.losAngeles
    var changes: [ObservedType: Date] = [:]
    var workoutSamples: [WorkoutSample] = []

    func needsAuthorizationRequest(for kinds: Set<HealthDataKind>) async throws -> Bool { needsAuthorization }
    func requestAuthorization(for kinds: Set<HealthDataKind>) async throws {}

    func sleepSegments(in window: DateInterval) async throws -> [SleepSegment] {
        sleep.filter { $0.interval.intersects(window) }
    }

    func hrvSamples(in interval: DateInterval) async throws -> [HRVAggregate.Sample] {
        hrv.filter { $0.startDate >= interval.start && $0.startDate <= interval.end }
            .sorted { $0.startDate < $1.startDate }
    }

    func restingHeartRateValues(in interval: DateInterval) async throws -> [Double] {
        restingHeartRate.filter { $0.date >= interval.start && $0.date <= interval.end }.map(\.value)
    }

    func latestVO2Max(before end: Date) async throws -> Double? {
        vo2Requests.append(end)
        return vo2Max
    }

    func dailySums(_ metric: CumulativeMetric, from start: Date, to end: Date) async -> [DailyValue] {
        if let total = fillEveryDay[metric] {
            var every: [DailyValue] = []
            var day = start
            while day < end {
                every.append(DailyValue(start: day, value: total))
                day = calendar.date(byAdding: .day, value: 1, to: day)!
            }
            return every
        }
        return (buckets[metric] ?? []).filter { $0.start >= start && $0.start < end }
    }

    func workouts(from start: Date, to end: Date) async throws -> [WorkoutSample] {
        workoutSamples.filter { $0.start >= start && $0.start <= end }
    }

    func vitalSamples(_ metric: VitalMetric, from start: Date, to end: Date) async -> [VitalSample] {
        (vitals[metric] ?? []).filter { $0.endDate >= start && $0.endDate <= end }
    }

    func collectChanges(
        for type: ObservedType,
        record: @Sendable (Date) async throws -> Void
    ) async throws {
        if let date = changes.removeValue(forKey: type) { try await record(date) }
    }
}

// MARK: - A network that answers from the test

final class StubNetwork: @unchecked Sendable {
    struct Recorded {
        let method: String
        let path: String
        let authorization: String?
        let body: Data
    }

    static let shared = StubNetwork()

    private let lock = NSLock()
    private var handler: (@Sendable (Recorded) throws -> (Int, Data))?
    private var log: [Recorded] = []

    var requests: [Recorded] { lock.withLock { log } }

    func reset(_ handler: (@Sendable (Recorded) throws -> (Int, Data))?) {
        lock.withLock {
            self.handler = handler
            log = []
        }
    }

    func handle(_ recorded: Recorded) throws -> (Int, Data) {
        let current: (@Sendable (Recorded) throws -> (Int, Data))? = lock.withLock {
            log.append(recorded)
            return handler
        }
        return try current?(recorded) ?? (200, Data())
    }

    func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: configuration)
    }
}

final class StubURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let recorded = StubNetwork.Recorded(
            method: request.httpMethod ?? "GET",
            path: request.url?.path ?? "",
            authorization: request.value(forHTTPHeaderField: "Authorization"),
            body: Self.body(of: request)
        )
        do {
            let (status, data) = try StubNetwork.shared.handle(recorded)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    private static func body(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

// MARK: - A token store in memory

final class MemoryTokenStore: TokenStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var session: StoredSession?

    init(_ session: StoredSession? = nil) { self.session = session }

    func load() -> StoredSession? { lock.withLock { session } }
    func save(_ session: StoredSession) throws { lock.withLock { self.session = session } }
    func clear() { lock.withLock { session = nil } }
}

// MARK: - JSON replies

enum Reply {
    /// `POST /api/sdk/token/refresh` answers `{ token: {...}, subject: { externalUserId } }`.
    static func tokens(
        access: String,
        refresh: String,
        accessExpiresAt: Date,
        refreshExpiresAt: Date = Date(timeIntervalSince1970: 1_800_000_000),
        user: String? = "u_1"
    ) -> Data {
        func text(_ date: Date) -> String { date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)) }
        let subject = user.map { #","subject":{"externalUserId":"\#($0)"}"# } ?? ""
        return Data(#"{"token":{"accessToken":"\#(access)","refreshToken":"\#(refresh)","tokenType":"Bearer","accessExpiresAt":"\#(text(accessExpiresAt))","refreshExpiresAt":"\#(text(refreshExpiresAt))","scopes":["/sdk/health/*"]}\#(subject)}"#.utf8)
    }

    static let accepted = Data(#"{"accepted":{"workouts":0,"days":1,"sleepSessions":0}}"#.utf8)
    static func error(_ code: String) -> Data { Data(#"{"error":"nope","code":"\#(code)"}"#.utf8) }
}

enum Path {
    static let upload = "/api/sdk/health/apple-health"
    static let refresh = "/api/sdk/token/refresh"
    static let revoke = "/api/sdk/token/revoke"
}

func makeTemporaryDirectory() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("VitadelHealthTests-\(UUID().uuidString)")
}

struct StubError: Error {}

func jsonObject(_ data: Data) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
}
