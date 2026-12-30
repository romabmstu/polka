import CryptoKit
import Darwin
import Foundation

/// A single atomic library with private backups. Generations order writes from
/// this instance. A directory lock also covers the read/backup/rename sequence
/// when an older instance is still finishing a save.
public actor LibraryStore {
    public enum StoreError: Error, Equatable {
        case unsupportedVersion(Int)
        case corruptFileQuarantined
    }

    public nonisolated let fileURL: URL
    public private(set) var restoredFromBackup = false
    private let fileManager = FileManager()
    private var lastSaveGeneration: Int?
    private var lastFingerprint: SHA256.Digest?
    private var directory: URL { fileURL.deletingLastPathComponent() }
    private var recovery: URL { directory.appending(path: "Recovery", directoryHint: .isDirectory) }

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    /// `~/Library/Application Support/<folder>/library.json`
    public static func defaultFileURL(folder: String = "Polka") throws -> URL {
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        return support.appending(path: folder, directoryHint: .isDirectory).appending(path: "library.json")
    }

    public func load() throws -> Library {
        try withDirectoryLock {
            restoredFromBackup = false
            guard let data = try currentData() else {
                lastFingerprint = nil
                return Library()
            }
            do {
                let library = try Self.decode(data)
                lastFingerprint = SHA256.hash(data: data)
                return library
            } catch is DecodingError {
                return try recover(from: data)
            }
        }
    }

    /// A damaged primary file never replaces a good backup. Restore atomically
    /// so an interrupted recovery leaves either the original or the restored file.
    private func recover(from damaged: Data) throws -> Library {
        let stamp = ISO8601DateFormatter().string(from: .now).replacingOccurrences(of: ":", with: "-")
        let copy = fileURL.deletingPathExtension().appendingPathExtension("unreadable-\(stamp)-\(UUID()).json")
        for backup in automaticBackups() {
            guard let data = try? Data(contentsOf: backup), let library = try? Self.decode(data) else { continue }
            try write(damaged, to: copy)
            try write(data, to: fileURL)
            lastFingerprint = SHA256.hash(data: data)
            restoredFromBackup = true
            return library
        }
        try fileManager.moveItem(at: fileURL, to: copy)
        lastFingerprint = nil
        throw StoreError.corruptFileQuarantined
    }

    /// Returns the location of an unexpected external edit, kept outside the
    /// rotating backups so that neither user's changes are silently discarded.
    @discardableResult
    public func save(_ library: Library, generation: Int? = nil) throws -> URL? {
        if let generation, let lastSaveGeneration, generation <= lastSaveGeneration { return nil }
        var updated = library
        updated.version = Library.currentVersion
        let data = try Self.makeEncoder().encode(updated)
        let conflict: URL? = try withDirectoryLock {
            var conflict: URL?
            if let existing = try currentData() {
                if existing == data { return nil }
                try Self.checkVersion(existing)
                try prepareDirectory(recovery)
                let changed = SHA256.hash(data: existing) != lastFingerprint
                let backup = recovery.appending(path: "\(changed ? "conflict" : "auto")-\(UUID()).json")
                try write(existing, to: backup)
                if changed { conflict = backup }
            }
            try write(data, to: fileURL)
            for old in automaticBackups().dropFirst(20) { try? fileManager.removeItem(at: old) }
            return conflict
        }
        lastFingerprint = SHA256.hash(data: data)
        if let generation { lastSaveGeneration = generation }
        return conflict
    }

    private func currentData() throws -> Data? {
        do {
            let values = try fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else {
                throw CocoaError(.fileReadUnknown)
            }
            return try Data(contentsOf: fileURL)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
    }

    /// Only our own regular auto-<UUID>.json files qualify for restore or cleanup.
    private func automaticBackups() -> [URL] {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey]
        guard (try? recovery.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
            let files = try? fileManager.contentsOfDirectory(at: recovery, includingPropertiesForKeys: Array(keys))
        else { return [] }
        return files.compactMap { file -> (URL, Date)? in
            let name = file.deletingPathExtension().lastPathComponent
            guard file.pathExtension == "json", name.hasPrefix("auto-"),
                UUID(uuidString: String(name.dropFirst(5))) != nil,
                let values = try? file.resourceValues(forKeys: keys),
                values.isRegularFile == true, values.isSymbolicLink != true
            else { return nil }
            return (file, values.contentModificationDate ?? .distantPast)
        }.sorted { $0.1 > $1.1 }.map(\.0)
    }

    private func prepareDirectory(_ url: URL) throws {
        try fileManager.createDirectory(
            at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else { throw CocoaError(.fileWriteUnknown) }
    }

    private func withDirectoryLock<T>(_ action: () throws -> T) throws -> T {
        try prepareDirectory(directory)
        let fd = open(directory.path(percentEncoded: false), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return try action()
    }

    /// Set permissions before writing any contents and publish only a fully
    /// written file. A failed write, close or rename leaves the old file intact.
    private func write(_ data: Data, to url: URL) throws {
        let temp = url.deletingLastPathComponent().appending(path: ".\(UUID()).tmp")
        let path = temp.path(percentEncoded: false)
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try file.write(contentsOf: data)
            try file.synchronize()
            try file.close()
            guard rename(path, url.path(percentEncoded: false)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } catch {
            try? fileManager.removeItem(at: temp)
            throw error
        }
    }

    private struct VersionHeader: Decodable {
        var version: Int
    }

    private static func checkVersion(_ data: Data) throws {
        if let header = try? JSONDecoder().decode(VersionHeader.self, from: data),
            header.version > Library.currentVersion
        {
            throw StoreError.unsupportedVersion(header.version)
        }
    }

    private static func decode(_ data: Data) throws -> Library {
        try checkVersion(data)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var library = try decoder.decode(Library.self, from: data)
        library.repair()
        return library
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}
