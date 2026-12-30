import AppKit
import PolkaCore
import PolkaSystem
import Testing

@MainActor
@Suite struct StorageTests {
    private let folder = FileManager.default.temporaryDirectory.appending(path: "polka-model-\(UUID())")
    private var fileURL: URL { folder.appending(path: "library.json") }

    @Test func simultaneousImageExportsArePrivateAndDoNotOverwriteEachOther() async throws {
        let manager = FileManager.default
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: folder) }
        let shelf = ShelfModel()
        let date = Date.now
        async let first = shelf.add(png: Data([1]), copiedAt: date, in: folder)
        async let second = shelf.add(png: Data([2]), copiedAt: date, in: folder)
        let results = await (first, second)
        #expect(results.0 && results.1)
        let contents = try shelf.items.map { try Data(contentsOf: $0.url) }
        #expect(Set(contents) == [Data([1]), Data([2])])
        for item in shelf.items {
            let attributes = try manager.attributesOfItem(atPath: item.url.path)
            #expect(attributes[.posixPermissions] as? Int == 0o600)
        }
        let failed = await shelf.add(png: Data([3]), copiedAt: date, in: fileURL)
        #expect(!failed)
        #expect(shelf.items.count == 2)
    }

    @Test func oldOrCancelledBrowserReadsDoNotReplaceTheCurrentPage() async throws {
        let model = TabsModel(store: nil)
        let first = PageReference(url: try #require(URL(string: "https://first.example")))
        let last = PageReference(url: try #require(URL(string: "https://last.example")))
        let result = await model.capture(in: .chrome) { _ in
            _ = await model.capture(in: .safari) { _ in SaveRequest(source: "Safari", current: [last]) }
            return SaveRequest(source: "Chrome", current: [first])
        }
        #expect(result?.current == [first])
        #expect(model.currentPage == last)
        #expect(model.browserState == .ready(.safari))
        let cancelled = Task {
            await model.capture(in: .chrome) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
                throw BrowserBridge.Failure.notAuthorized(.chrome)
            }
        }
        #expect(await cancelled.value == nil)
        #expect(model.browserState == .ready(.safari))
        #expect(model.currentPage == last)
    }

    @Test func undoDoesNotDiscardChangesMadeAfterDeletion() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = TabsModel(store: LibraryStore(fileURL: fileURL))
        await model.load()
        let group = model.createGroup(named: "Work")
        model.deleteGroup(group)
        #expect(model.canUndo)
        model.undo()
        #expect(model.library.group(group) != nil)
        model.deleteGroup(group)
        let added = model.createGroup(named: "Keep")
        model.undo()
        #expect(model.library.group(added) != nil)
        try await model.flush()
        #expect(try await LibraryStore(fileURL: fileURL).load().group(added) != nil)
    }

    @Test func immediateQuitFlushesLatestSnapshotEvenAfterFailedSave() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = TabsModel(store: LibraryStore(fileURL: fileURL))
        await model.load()
        let parent = model.createGroup(named: "Work")
        try await model.flush()
        let original = try Data(contentsOf: fileURL)
        let obstruction = folder.appending(path: "Recovery")
        try Data("file".utf8).write(to: obstruction)
        let child = model.createGroup(named: "Child", parentID: parent)
        do {
            try await model.flush()
            Issue.record("Save succeeded without a backup")
        } catch {
            #expect(model.hasUnsavedChanges)
            #expect(model.saveError != nil)
        }
        #expect(try Data(contentsOf: fileURL) == original)
        try FileManager.default.removeItem(at: obstruction)
        for index in 0..<50 { model.updateGroup(child) { $0.name = "Child \(index)" } }
        try await model.flush()
        #expect(!model.hasUnsavedChanges)
        #expect(model.saveError == nil)
        let restored = try await LibraryStore(fileURL: fileURL).load()
        #expect(restored.group(child)?.name == "Child 49")
        #expect(restored.group(child)?.parentID == parent)
    }

    @Test func externalURLsCopyWhileLocalDragsMoveOnlyTheSelectedTab() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = TabsModel(store: LibraryStore(fileURL: fileURL))
        await model.load()
        let first = model.library.defaultGroupID
        let second = model.createGroup(named: "Second")
        let third = model.createGroup(named: "Third")
        let url = try #require(URL(string: "https://example.org"))
        model.add([PageReference(url: url, title: "First")], to: first)
        let addition = model.add([PageReference(url: url, title: "Second")], to: second)
        let tab = try #require(addition.added.first)
        model.accept([TabTransfer(url: url)], in: third)
        #expect(model.library.group(first)?.tabs.count == 1)
        #expect(model.library.group(second)?.tabs.count == 1)
        #expect(model.library.group(third)?.tabs.count == 1)
        let fourth = model.createGroup(named: "Fourth")
        model.accept([TabTransfer(tab: tab)], in: fourth)
        #expect(model.library.group(first)?.tabs.count == 1)
        #expect(model.library.group(second)?.tabs.isEmpty == true)
        #expect(model.library.group(fourth)?.tabs == [tab])
        try await model.flush()
    }

    @Test func dragProviderKeepsLocalIDAndExportsURL() async throws {
        let url = try #require(URL(string: "https://example.org"))
        let tab = SavedTab(title: "Work", url: url)
        let source = TabTransfer(tab: tab)
        let provider = NSItemProvider()
        provider.register(source)
        let local = try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadTransferable(type: TabTransfer.self) { continuation.resume(with: $0) }
        }
        #expect(local.localID == tab.id)
        let exported = try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadTransferable(type: URL.self) { continuation.resume(with: $0) }
        }
        #expect(exported == url)
        let browser = NSItemProvider(object: url as NSURL)
        let dropped = try await withCheckedThrowingContinuation { continuation in
            _ = browser.loadTransferable(type: TabTransfer.self) { continuation.resume(with: $0) }
        }
        #expect(dropped.url == url)
        #expect(dropped.localID == nil)
    }

    @Test func shelfFindsRenamedFilesAndDoesNotConfuseHiddenFoldersWithTrash() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let hidden = folder.appending(path: ".TrashArchive")
        try FileManager.default.createDirectory(at: hidden, withIntermediateDirectories: true)
        let original = hidden.appending(path: "first")
        let renamed = hidden.appending(path: "renamed")
        try Data("content".utf8).write(to: original)
        let shelf = ShelfModel()
        shelf.add([original])
        try FileManager.default.moveItem(at: original, to: renamed)
        shelf.refresh()
        let item = try #require(shelf.items.first)
        #expect(item.name == "renamed")
        #expect(!item.isMissing)
        shelf.add([renamed])
        #expect(shelf.items.count == 1)
        try FileManager.default.removeItem(at: renamed)
        shelf.refresh()
        #expect(shelf.items.first?.isMissing == true)
    }
}
