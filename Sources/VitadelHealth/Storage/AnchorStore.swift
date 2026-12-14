import CryptoKit
import Foundation
import HealthKit

/// Saves the Health query anchor of each type, so the next query returns only what changed.
/// Ported from the iPhone app's `FileHealthKitSyncAnchorStore`: one account per install here,
/// so files are keyed by type only, and they stay readable while the phone is locked.
final class AnchorStore: @unchecked Sendable {
    private let directory: URL
    private let fileManager: FileManager
    private let lock = NSLock()

    init(directory: URL, fileManager: FileManager = .default) {
        self.directory = directory
        self.fileManager = fileManager
    }

    func anchor(for sampleType: HKSampleType) -> HKQueryAnchor? {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? Data(contentsOf: fileURL(for: sampleType)) else { return nil }
        return try? NSKeyedUnarchiver.unarchivedObject(ofClass: HKQueryAnchor.self, from: data)
    }

    func save(_ anchor: HKQueryAnchor?, for sampleType: HKSampleType) throws {
        guard let anchor else { return }
        lock.lock()
        defer { lock.unlock() }
        try Files.prepare(directory, fileManager: fileManager)
        let data = try NSKeyedArchiver.archivedData(withRootObject: anchor, requiringSecureCoding: true)
        try Files.write(data, to: fileURL(for: sampleType))
    }

    func purge() {
        lock.lock()
        defer { lock.unlock() }
        try? fileManager.removeItem(at: directory)
    }

    private func fileURL(for sampleType: HKSampleType) -> URL {
        let key = SHA256.hash(data: Data(sampleType.identifier.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return directory.appendingPathComponent("anchor-v1-\(key).data")
    }
}
