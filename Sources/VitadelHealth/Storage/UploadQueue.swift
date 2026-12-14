import Foundation

/// Request bodies waiting to be sent, one file each, oldest first.
///
/// A file stays until the server accepts it, so a killed app, a dropped network or a full
/// plan loses nothing. Sending a body twice is safe: the server upserts by id and date.
final class UploadQueue: @unchecked Sendable {
    struct Entry: Equatable, Sendable {
        let url: URL
        let sequence: Int
        let windowKey: String
        func body() throws -> Data { try Data(contentsOf: url) }
    }

    private let directory: URL
    private let fileManager: FileManager
    private let lock = NSLock()

    init(directory: URL, fileManager: FileManager = .default) {
        self.directory = directory
        self.fileManager = fileManager
    }

    var count: Int { entries().count }

    /// Files in send order. A name reads `<sequence>_<windowKey>.json`.
    func entries() -> [Entry] {
        lock.lock()
        defer { lock.unlock() }
        return listEntries()
    }

    /// Adds a body. A body already waiting for the same window is replaced: the new read is newer.
    func enqueue(_ body: Data, windowKey: String) throws {
        lock.lock()
        defer { lock.unlock() }
        try Files.prepare(directory, fileManager: fileManager)
        let existing = listEntries()
        for entry in existing where entry.windowKey == windowKey {
            try? fileManager.removeItem(at: entry.url)
        }
        let next = (existing.map(\.sequence).max() ?? 0) + 1
        let name = String(format: "%010d", next) + "_" + windowKey + ".json"
        try Files.write(body, to: directory.appendingPathComponent(name))
    }

    func remove(_ entry: Entry) {
        lock.lock()
        defer { lock.unlock() }
        try? fileManager.removeItem(at: entry.url)
    }

    func purge() {
        lock.lock()
        defer { lock.unlock() }
        try? fileManager.removeItem(at: directory)
    }

    private func listEntries() -> [Entry] {
        let urls = (try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return urls.compactMap { url -> Entry? in
            guard url.pathExtension == "json" else { return nil }
            let stem = url.deletingPathExtension().lastPathComponent
            let parts = stem.split(separator: "_", maxSplits: 1).map(String.init)
            guard parts.count == 2, let sequence = Int(parts[0]) else { return nil }
            return Entry(url: url, sequence: sequence, windowKey: parts[1])
        }
        .sorted { $0.sequence < $1.sequence }
    }
}
