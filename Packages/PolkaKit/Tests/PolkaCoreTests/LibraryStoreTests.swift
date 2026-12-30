import Foundation
import Testing

@testable import PolkaCore

@Suite struct LibraryStoreTests {
    private let directory: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory.appending(path: "polka-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    @Test func roundTripsAndRestrictsPermissions() async throws {
        let store = LibraryStore(fileURL: directory.appending(path: "library.json"))
        var library = Library()
        library.add([PageReference(url: URL(string: "https://swift.org")!, title: "Swift")], to: library.groups[0].id)

        try await store.save(library)
        let loaded = try await store.load()

        #expect(loaded.groups.map(\.id) == library.groups.map(\.id))
        #expect(loaded.groups[0].tabs.map(\.url) == library.groups[0].tabs.map(\.url))
        #expect(loaded.lastUsedGroupID == library.lastUsedGroupID)
        let attributes = try FileManager.default.attributesOfItem(atPath: store.fileURL.path(percentEncoded: false))
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }

    @Test func missingFileGivesEmptyLibrary() async throws {
        let store = LibraryStore(fileURL: directory.appending(path: "none.json"))
        #expect(try await store.load().groups.count == 1)
    }

    @Test func keepsPreviousLibraryBeforeSaving() async throws {
        let store = LibraryStore(fileURL: directory.appending(path: "library.json"))
        var library = Library()
        library.add([PageReference(url: URL(string: "https://example.com")!)], to: library.groups[0].id)
        try await store.save(library)
        library.removeTab(library.groups[0].tabs[0].id)
        try await store.save(library)
        let recovery = directory.appending(path: "Recovery")
        let backup = try #require(FileManager.default.contentsOfDirectory(at: recovery, includingPropertiesForKeys: nil).first)
        let recovered = try await LibraryStore(fileURL: backup).load()
        #expect(recovered.groups[0].tabs.count == 1)
    }

    @Test func loadsOlderLibrariesBeforeAddingNestedGroups() async throws {
        let url = directory.appending(path: "library.json")
        let store = LibraryStore(fileURL: url)
        var old = Library()
        old.add([PageReference(url: URL(string: "https://example.com")!)], to: old.groups[0].id)
        try await store.save(old)
        var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        json["version"] = 1
        try JSONSerialization.data(withJSONObject: json).write(to: url)
        var loaded = try await store.load()
        let parent = loaded.groups[0].id
        let child = loaded.createGroup(named: "Child", parentID: parent)
        try await store.save(loaded)
        let restored = try await store.load()
        #expect(restored.group(parent)?.tabs.count == 1)
        #expect(restored.group(child.id)?.parentID == parent)
        #expect(restored.version == 2)
    }

    @Test func corruptFileIsMovedAsideNotOverwritten() async throws {
        let url = directory.appending(path: "library.json")
        try Data("{ not json".utf8).write(to: url)
        let store = LibraryStore(fileURL: url)

        await #expect(throws: LibraryStore.StoreError.corruptFileQuarantined) { try await store.load() }

        let leftovers = try FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))
        #expect(leftovers.contains { $0.hasPrefix("library.unreadable-") })
        #expect(!FileManager.default.fileExists(atPath: url.path(percentEncoded: false)))
    }

    @Test func readFailureDoesNotQuarantineTheSource() async throws {
        let store = LibraryStore(fileURL: directory)
        await #expect(throws: (any Error).self) { try await store.load() }
        #expect(FileManager.default.fileExists(atPath: directory.path(percentEncoded: false)))
    }

    @Test func newerFormatIsLeftUntouched() async throws {
        let url = directory.appending(path: "library.json")
        try Data(#"{"version": 99, "groups": []}"#.utf8).write(to: url)
        let store = LibraryStore(fileURL: url)

        await #expect(throws: LibraryStore.StoreError.unsupportedVersion(99)) { try await store.load() }
        #expect(FileManager.default.fileExists(atPath: url.path(percentEncoded: false)))
    }

    @Test func saveDoesNotOverwriteNewerFormatWrittenAfterLoad() async throws {
        let url = directory.appending(path: "library.json")
        let store = LibraryStore(fileURL: url)
        let loaded = try await store.load()
        let newer = Data(#"{"version": 99, "groups": []}"#.utf8)
        try newer.write(to: url)
        await #expect(throws: LibraryStore.StoreError.unsupportedVersion(99)) { try await store.save(loaded) }
        #expect(try Data(contentsOf: url) == newer)
    }

    @Test func olderSaveCannotOverwriteNewerSnapshot() async throws {
        let store = LibraryStore(fileURL: directory.appending(path: "library.json"))
        var old = Library()
        let group = old.groups[0].id
        old.add([PageReference(url: URL(string: "https://example.com/old")!)], to: group)
        var newer = old
        newer.add([PageReference(url: URL(string: "https://example.com/new")!)], to: group)
        try await store.save(newer, generation: 2)
        try await store.save(old, generation: 1)
        #expect(try await store.load().group(group)?.tabs.count == 2)
    }

    @Test func damagedLibraryRecoversLatestReadableBackupAndKeepsBrokenBytes() async throws {
        let url = directory.appending(path: "library.json")
        let store = LibraryStore(fileURL: url)
        var library = Library()
        try await store.save(library)
        let parent = library.createGroup(named: "Work")
        let child = library.createGroup(named: "Reading", parentID: parent.id)
        library.add([PageReference(url: URL(string: "https://example.com")!)], to: child.id)
        try await store.save(library)
        library.deleteGroup(child.id)
        try await store.save(library)

        let broken = Data("{ partial write".utf8)
        try broken.write(to: url)
        let backup = directory.appending(path: "Recovery/auto-\(UUID().uuidString).json")
        try broken.write(to: backup)
        try FileManager.default.setAttributes([.modificationDate: Date.distantFuture], ofItemAtPath: backup.path)
        let recovered = try await store.load()
        #expect(recovered.group(child.id)?.parentID == parent.id)
        #expect(recovered.group(child.id)?.tabs.count == 1)
        #expect(try await LibraryStore(fileURL: url).load() == recovered)
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let original = try #require(files.first { $0.lastPathComponent.hasPrefix("library.unreadable-") })
        #expect(try Data(contentsOf: original) == broken)
        #expect(try Data(contentsOf: backup) == broken)
    }

    @Test func unchangedSnapshotsDoNotDisplaceBackupsOrRemoveUnrelatedFiles() async throws {
        let store = LibraryStore(fileURL: directory.appending(path: "library.json"))
        let recovery = directory.appending(path: "Recovery")
        let unrelated = recovery.appending(path: "auto-notes.json")
        try FileManager.default.createDirectory(at: recovery, withIntermediateDirectories: true)
        try Data("notes".utf8).write(to: unrelated)
        try FileManager.default.setAttributes([.creationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: unrelated.path)
        var library = Library()
        try await store.save(library)
        library.createGroup(named: "First")
        for generation in 1...25 { try await store.save(library, generation: generation) }
        let files = try FileManager.default.contentsOfDirectory(at: recovery, includingPropertiesForKeys: nil)
        #expect(files.count == 2)
        #expect(FileManager.default.fileExists(atPath: unrelated.path))
        for number in 1...25 {
            library.createGroup(named: String(number))
            try await store.save(library)
        }
        let retained = try FileManager.default.contentsOfDirectory(at: recovery, includingPropertiesForKeys: nil)
        #expect(retained.count == 21)
        #expect(FileManager.default.fileExists(atPath: unrelated.path))
    }

    @Test func savePreservesConcurrentChangesOutsideBackupRotation() async throws {
        let url = directory.appending(path: "library.json")
        let local = LibraryStore(fileURL: url)
        let other = LibraryStore(fileURL: url)
        var library = try await local.load()
        var external = try await other.load()
        external.createGroup(named: "Saved elsewhere")
        try await other.save(external)
        let expected = try Data(contentsOf: url)
        for index in 0...21 {
            library.createGroup(named: String(index))
            try await local.save(library)
        }
        let recovery = directory.appending(path: "Recovery")
        let files = try FileManager.default.contentsOfDirectory(at: recovery, includingPropertiesForKeys: nil)
        let preserved = try #require(files.first { $0.lastPathComponent.hasPrefix("conflict-") })
        #expect(try Data(contentsOf: preserved) == expected)
        #expect(try await local.load().groups.first?.name == "21")
    }

    @Test func backupDirectoryLinkCannotRedirectBackupsOrCleanup() async throws {
        let url = directory.appending(path: "library.json")
        let store = LibraryStore(fileURL: url)
        var library = Library()
        try await store.save(library)
        let expected = try Data(contentsOf: url)
        let elsewhere = directory.appending(path: "elsewhere")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: directory.appending(path: "Recovery"), withDestinationURL: elsewhere)
        library.createGroup(named: "New")
        await #expect(throws: (any Error).self) { try await store.save(library) }
        #expect(try Data(contentsOf: url) == expected)
        #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path).isEmpty)
    }
}
