import Foundation

/// File helpers shared by the stores.
///
/// Every file is readable after the first unlock, not only while the phone is open:
/// background delivery wakes the app with the phone locked. The folder stays out of
/// device backups, because Health data and queued uploads belong to this device.
enum Files {
    static let protection = FileProtectionType.completeUntilFirstUserAuthentication

    /// `Application Support/VitadelHealth`, or a folder the tests choose.
    static func rootDirectory(fileManager: FileManager = .default) -> URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        return base.appendingPathComponent("VitadelHealth", isDirectory: true)
    }

    static func prepare(_ directory: URL, fileManager: FileManager = .default) throws {
        try fileManager.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.protectionKey: protection]
        )
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutable = directory
        try mutable.setResourceValues(values)
    }

    static func write(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
