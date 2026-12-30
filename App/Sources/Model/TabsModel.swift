import AppKit
import CoreTransferable
import Observation
import OSLog
import PolkaCore
import PolkaSystem
import UniformTypeIdentifiers

/// A browser drop is a copy. Only a drag originating in this process can
/// move a saved tab, even if several groups contain the same address.
struct TabTransfer: Codable, Transferable {
    private static let session = UUID()
    private let origin: UUID?
    private let id: UUID?
    let url: URL

    var localID: UUID? { origin == Self.session ? id : nil }

    init(tab: SavedTab) {
        origin = Self.session
        id = tab.id
        url = tab.url
    }

    init(url: URL) {
        origin = nil
        id = nil
        self.url = url
    }

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: UTType(exportedAs: "io.github.romabmstu.polka.tab", conformingTo: .data))
            .visibility(.ownProcess)
        ProxyRepresentation(exporting: { $0.url }, importing: { TabTransfer(url: $0) })
    }
}

@MainActor
@Observable
final class TabsModel {
    enum BrowserState: Equatable {
        case unknown, noBrowser, notAuthorized(Browser), ready(Browser)
    }

    private(set) var library = Library()
    private(set) var isLoaded = false
    /// A blocking load error or a warning after successful recovery.
    private(set) var loadError: String?
    private(set) var saveError: String?
    var selectedGroupID: UUID?
    var query = ""

    private(set) var currentPage: PageReference?
    private(set) var isReadingPage = false
    private(set) var browserState: BrowserState = .unknown
    /// Browsers the user can be asked about, most recently used first.
    @ObservationIgnored private var recentBrowsers: [String] = []
    @ObservationIgnored private var activationObserver: NSObjectProtocol?
    @ObservationIgnored private var captureGeneration = 0

    @ObservationIgnored private let store: LibraryStore?
    @ObservationIgnored private let browsers = BrowserBridge()
    @ObservationIgnored private var pendingSave: Task<Void, Never>?
    @ObservationIgnored private var changeGeneration = 0
    @ObservationIgnored private var savedGeneration = 0
    private var undoSnapshot: Library?
    @ObservationIgnored private let log = Logger(subsystem: "Polka", category: "tabs")

    init(store: LibraryStore?) {
        self.store = store
    }

    convenience init() {
        self.init(store: (try? LibraryStore.defaultFileURL()).map(LibraryStore.init))
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            guard let id = app?.bundleIdentifier, Browser(bundleIdentifier: id) != nil else { return }
            MainActor.assumeIsolated {
                guard let self else { return }
                self.recentBrowsers.removeAll { $0 == id }
                self.recentBrowsers.insert(id, at: 0)
            }
        }
    }

    var hasBrowserAccess: Bool {
        if case .ready = browserState { return true }
        return false
    }

    var currentBrowser: Browser? {
        switch browserState {
        case .ready(let browser), .notAuthorized(let browser): browser
        default: nil
        }
    }

    var selectedGroup: TabGroup? {
        selectedGroupID.flatMap(library.group) ?? library.orderedGroups.first
    }

    var currentPageGroups: [TabGroup] {
        currentPage.map { library.groups(containing: $0.url) } ?? []
    }

    // MARK: Loading and saving

    func load() async {
        guard let store else {
            loadError = String(localized: "Could not find the Application Support folder.")
            return
        }
        do {
            library = try await store.load()
            if await store.restoredFromBackup {
                loadError = String(localized: "Tabs restored from a backup. Recent changes may be missing. The damaged file was kept.")
            }
            isLoaded = true
        } catch LibraryStore.StoreError.unsupportedVersion {
            loadError = String(localized: "Your tabs were saved by a newer version of Polka. Update Polka to open them.")
        } catch LibraryStore.StoreError.corruptFileQuarantined {
            log.error("Library unreadable, moved aside")
            library = Library()
            isLoaded = true
            loadError = String(localized: "The tab library was damaged. A copy was kept next to it and a new one was started.")
        } catch {
            log.error("Could not read library: \(error.localizedDescription, privacy: .private)")
            loadError = String(localized: "Could not read the tab library. Your changes will not be saved.")
        }
    }

    private func scheduleSave() {
        guard isLoaded else { return }
        changeGeneration += 1
        let generation = changeGeneration
        pendingSave?.cancel()
        let snapshot = library
        pendingSave = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, let self else { return }
            try? await self.persist(snapshot, generation: generation)
        }
    }

    private func persist(_ snapshot: Library, generation: Int) async throws {
        guard let store else { throw CocoaError(.fileWriteUnknown) }
        do {
            if try await store.save(snapshot, generation: generation) != nil {
                loadError = String(localized: "Tabs changed on disk. Your edits were saved. Look for the other version in Recovery (conflict-*.json).")
            }
            savedGeneration = max(savedGeneration, generation)
            if changeGeneration == generation { saveError = nil }
        } catch {
            guard generation > savedGeneration else { return }
            log.error("Saving library failed: \(error.localizedDescription, privacy: .private)")
            saveError = String(localized: "Could not save tabs. Check available disk space and folder permissions, then try again.")
            throw error
        }
    }

    var hasUnsavedChanges: Bool { changeGeneration != savedGeneration }

    /// Wait for a pending write, then persist the newest snapshot. Changes may
    /// arrive while disk I/O is in progress, so keep flushing until caught up.
    func flush() async throws {
        guard isLoaded, hasUnsavedChanges else { return }
        let pending = pendingSave
        pending?.cancel()
        await pending?.value
        while hasUnsavedChanges {
            try await persist(library, generation: changeGeneration)
        }
        pendingSave = nil
    }

    private func mutate(undoable: Bool = false, _ change: (inout Library) -> Void) {
        guard isLoaded else { return }
        // A whole-library undo is valid only until the next edit.
        undoSnapshot = undoable ? library : nil
        change(&library)
        scheduleSave()
    }

    var canUndo: Bool { undoSnapshot != nil }

    func undo() {
        guard let snapshot = undoSnapshot else { return }
        undoSnapshot = nil
        library = snapshot
        scheduleSave()
    }

    // MARK: Browsers

    /// Reads the page open in the frontmost (or most recently used) browser.
    @discardableResult
    func refreshCurrentPage() async -> PageReference? {
        await captureFrontWindow()?.current.first
    }

    /// The current tab and the rest of the front window of the browser the
    /// user is most likely talking about.
    func captureFrontWindow() async -> SaveRequest? {
        await capture(in: BrowserBridge.preferredBrowser(recent: recentBrowsers)) { [browsers] browser in
            let front = try await browsers.tabs(in: browser, frontWindowOnly: true)
            guard let page = front.first(where: \.isCurrent)?.page else { return nil }
            return SaveRequest(source: browser.name, current: [page], window: front.map(\.page))
        }
    }

    func capture(in browser: Browser?, read: (Browser) async throws -> SaveRequest?) async -> SaveRequest? {
        guard !Task.isCancelled else { return nil }
        captureGeneration += 1
        let generation = captureGeneration
        isReadingPage = true
        defer { if captureGeneration == generation { isReadingPage = false } }
        guard let browser else {
            browserState = .noBrowser
            currentPage = nil
            return nil
        }
        do {
            let request = try await read(browser)
            guard !Task.isCancelled else { return nil }
            // A hotkey still needs its own result if the panel refreshed while
            // waiting. Only the newest request can update the visible row.
            if generation == captureGeneration {
                browserState = .ready(browser)
                currentPage = request?.current.first
            }
            return request
        } catch BrowserBridge.Failure.notAuthorized(let denied) {
            guard generation == captureGeneration, !Task.isCancelled else { return nil }
            browserState = .notAuthorized(denied)
            currentPage = nil
        } catch {
            guard generation == captureGeneration, !Task.isCancelled else { return nil }
            log.error("Reading \(browser.name, privacy: .public) tabs failed: \(error.localizedDescription, privacy: .private)")
            browserState = .ready(browser)
            currentPage = nil
        }
        return nil
    }

    /// Group IDs in the order the save picker offers them: the last one used
    /// first, then the library order.
    var saveTargets: [TabGroup] {
        var groups = library.orderedGroups
        if let last = library.lastUsedGroupID, let index = groups.firstIndex(where: { $0.id == last }) {
            groups.insert(groups.remove(at: index), at: 0)
        }
        return groups
    }

    // MARK: Editing

    @discardableResult
    func add(_ pages: [PageReference], to groupID: UUID, at position: Int? = nil) -> Library.AddResult {
        var result = Library.AddResult()
        mutate { result = $0.add(pages, to: groupID, at: position) }
        return result
    }

    @discardableResult
    func createGroup(named name: String, color: GroupColor? = nil, parentID: UUID? = nil) -> UUID {
        var id = UUID()
        mutate { id = $0.createGroup(named: name, color: color, parentID: parentID).id }
        selectedGroupID = id
        return id
    }

    func updateGroup(_ id: UUID, _ change: (inout TabGroup) -> Void) {
        mutate { $0.updateGroup(id, change) }
    }

    func deleteGroup(_ id: UUID) {
        mutate(undoable: true) { $0.deleteGroup(id) }
        if selectedGroupID == id { selectedGroupID = nil }
    }

    func moveGroup(_ id: UUID, relativeTo target: UUID, after: Bool) {
        mutate { $0.moveGroup(id, relativeTo: target, after: after) }
    }

    func moveGroup(_ id: UUID, into parentID: UUID) {
        mutate { $0.moveGroup(id, into: parentID) }
    }

    func setGroupOrder(_ order: Library.GroupOrder) {
        mutate { $0.groupOrder = order }
    }

    func updateTab(_ id: UUID, _ change: (inout SavedTab) -> Void) {
        mutate { $0.updateTab(id, change) }
    }

    func removeTab(_ id: UUID) {
        mutate(undoable: true) { $0.removeTab(id) }
    }

    func moveTab(_ id: UUID, to groupID: UUID, before target: UUID? = nil) {
        mutate { $0.moveTab(id, to: groupID, before: target) }
    }

    func accept(_ transfers: [TabTransfer], in groupID: UUID, before target: UUID? = nil) {
        mutate { library in
            for transfer in transfers {
                if let id = transfer.localID {
                    guard target != nil || library.group(groupID)?.tabs.contains(where: { $0.id == id }) != true else { continue }
                    library.moveTab(id, to: groupID, before: target)
                } else if !transfer.url.isFileURL {
                    let index = target.flatMap { id in library.group(groupID)?.tabs.firstIndex { $0.id == id } }
                    library.add([PageReference(url: transfer.url)], to: groupID, at: index)
                }
            }
        }
    }

    // MARK: Opening

    /// Opens a saved page as a new tab in the browser window the user has
    /// open, not in a separate window.
    func open(_ tab: SavedTab) {
        guard URLNormalizer.isSavable(tab.url) else { return }
        mutate { $0.markOpened([tab.id]) }
        let url = tab.url
        Task { await openInTabs([url]) }
    }

    func openInNewWindow(_ tab: SavedTab) async {
        guard URLNormalizer.isSavable(tab.url) else { return }
        mutate { $0.markOpened([tab.id]) }
        await openInWindow([tab.url])
    }

    func openGroup(_ group: TabGroup, inNewWindow: Bool) async {
        let tabs = group.sortedTabs.filter { URLNormalizer.isSavable($0.url) }
        guard !tabs.isEmpty else { return }
        mutate { $0.markOpened(tabs.map(\.id)) }
        let urls = tabs.map(\.url)
        if inNewWindow {
            await openInWindow(urls)
        } else {
            await openInTabs(urls)
        }
    }

    /// New tabs in the front window of the browser in use; macOS opens the
    /// pages in the default browser when none of the supported ones is.
    private func openInTabs(_ urls: [URL]) async {
        guard let browser = BrowserBridge.browserForOpening(recent: recentBrowsers) else {
            urls.forEach { NSWorkspace.shared.open($0) }
            return
        }
        do {
            try await browsers.open(urls, in: browser, placement: .newTab)
        } catch {
            log.error("Opening in \(browser.name, privacy: .public) tabs failed: \(error.localizedDescription, privacy: .private)")
            await openWithoutScripting(urls, browser: browser)
        }
    }

    private func openInWindow(_ urls: [URL]) async {
        let browser = BrowserBridge.browserForOpening(recent: recentBrowsers) ?? currentBrowser ?? .safari
        do {
            try await browsers.open(urls, in: browser, placement: .newWindow)
        } catch {
            log.error("Opening a \(browser.name, privacy: .public) window failed: \(error.localizedDescription, privacy: .private)")
            await openWithoutScripting(urls, browser: browser)
        }
    }

    /// Used when the browser can't be scripted, for example when the user
    /// declined Automation access: Launch Services still opens the pages.
    private func openWithoutScripting(_ urls: [URL], browser: Browser) async {
        do {
            try await browsers.openWithApplication(urls, browser: browser)
        } catch {
            urls.forEach { NSWorkspace.shared.open($0) }
        }
    }
}
