import AppKit
import OSLog
import Observation
import PolkaCore
import PolkaSystem

/// System VPN services (through `scutil`), Tunnelblick configurations and
/// proxy-based client apps such as FSNT Client, shown as one list.
@MainActor
@Observable
final class VPNModel {
    private(set) var connections: [VPNConnection] = []
    private(set) var busy: Set<String> = []
    private(set) var lastError: String?
    private(set) var hasLoaded = false
    private(set) var systemStatusUnavailable = false
    private(set) var tunnelblickAccessDenied = false
    /// When each tunnel was first seen connected, to show session length.
    private(set) var connectedSince: [String: Date] = [:]
    /// App-managed clients that are open, connected or not.
    private(set) var runningApps: Set<String> = []
    private(set) var throneConfigured = false
    private(set) var thronePort: UInt16 = 9095
    @ObservationIgnored private var throne: ThroneClient?

    @ObservationIgnored private let preferences: Preferences
    @ObservationIgnored private let controller = VPNController()
    @ObservationIgnored private let tunnelblick = TunnelblickController()
    @ObservationIgnored private var polling: Task<Void, Never>?
    @ObservationIgnored private var refreshGeneration = 0
    @ObservationIgnored private var throneRevision = 0
    private(set) var switching = false
    @ObservationIgnored private var appLocations: [String: URL] = [:]
    @ObservationIgnored private let log = Logger(subsystem: "Polka", category: "vpn")

    init(preferences: Preferences, storedKey: String?) {
        self.preferences = preferences
        let savedPort = UserDefaults.standard.integer(forKey: "throneAPIPort")
        if let port = UInt16(exactly: savedPort), port > 0 { thronePort = port }
        if let key = storedKey, let client = try? ThroneClient(keyText: key, port: thronePort) {
            throne = client
            throneConfigured = true
        }
    }

    var hasUnknownStatus: Bool {
        !hasLoaded || systemStatusUnavailable || connections.contains { $0.status == .unknown }
    }

    var activeConnections: [VPNConnection] { connections.filter { $0.status.isActive } }
    var active: VPNConnection? { connections.first { $0.status.isActive } }
    var pending: VPNConnection? {
        connections.first { $0.status == .connecting || $0.status == .disconnecting }
    }

    /// Polls quickly while the panel is open and slowly otherwise, so the
    /// indicator in the notch stays roughly current at negligible cost.
    func startPolling(fast: Bool) {
        polling?.cancel()
        polling = Task { [weak self] in
            while !Task.isCancelled, self != nil {
                if self?.switching == false { await self?.refresh() }
                try? await Task.sleep(for: fast ? .seconds(2) : .seconds(15))
            }
        }
    }

    /// Query the providers concurrently. Publish the results only if the
    /// request is still current when the last provider replies.
    @discardableResult
    func refresh() async -> Bool {
        guard !Task.isCancelled else { return false }
        refreshGeneration += 1
        let generation = refreshGeneration
        async let system = controller.connections()
        async let tunnels = tunnelblickConnections()
        async let clients = appConnections()
        var list: [VPNConnection]
        var systemFailed = false
        do {
            list = try await system
        } catch {
            guard generation == refreshGeneration, !Task.isCancelled else { return false }
            systemFailed = true
            log.error("Listing VPN services failed: \(error.localizedDescription, privacy: .private)")
            list = connections.filter(\.isSystemService).map { $0.withStatus(.unknown) }
        }
        let (tunnelResult, appResult) = await (tunnels, clients)
        guard generation == refreshGeneration, !Task.isCancelled else { return false }
        list += tunnelResult.connections
        for client in appResult.connections {
            // Avoid showing a manually added Happ or WireGuard twice.
            if let id = client.providerBundleID, !supportsThrone(client) {
                let app = VPNApp(bundleID: id, name: client.name)
                if list.contains(where: { $0.isSystemService && app.provides($0.providerBundleID) }) { continue }
            }
            list.append(client)
        }

        systemStatusUnavailable = systemFailed || tunnelResult.failed
        tunnelblickAccessDenied = tunnelResult.accessDenied
        runningApps = appResult.running
        publish(list)
        hasLoaded = true
        return true
    }

    private func publish(_ list: [VPNConnection]) {
        let now = Date.now
        var dates: [String: Date] = [:]
        for connection in list where connection.status.isActive {
            dates[connection.id] = connectedSince[connection.id] ?? now
        }
        if dates != connectedSince { connectedSince = dates }
        if list != connections { connections = list }
    }

    func configureThrone(key: String, port: UInt16) async throws {
        guard port > 0 else { throw ThroneClient.Failure.connection }
        let client = try ThroneClient(keyText: key, port: port)
        throneRevision += 1
        let revision = throneRevision
        guard try await client.status() != .unknown else { throw ThroneClient.Failure.protocolError }
        try Task.checkCancellation()
        guard revision == throneRevision else { throw CancellationError() }
        try ThroneKeychain.save(key.trimmingCharacters(in: .whitespacesAndNewlines))
        throne = client
        thronePort = port
        UserDefaults.standard.set(Int(port), forKey: "throneAPIPort")
        throneConfigured = true
        await refresh()
        guard revision == throneRevision else { throw CancellationError() }
    }

    func removeThrone() throws {
        try ThroneKeychain.remove()
        throneRevision += 1
        throne = nil
        throneConfigured = false
        Task { await refresh() }
    }

    func supportsThrone(_ connection: VPNConnection) -> Bool {
        connection.isAppManaged && connection.providerBundleID?.lowercased() == "moe.throne.macosx" && throneConfigured
    }

    /// A saved key alone says nothing about the current API or tunnel state.
    var throneAPIAvailable: Bool {
        connections.contains { supportsThrone($0) && $0.status != .unknown }
    }

    func refreshThroneStatus() async {
        guard !switching, let connection = connections.first(where: { supportsThrone($0) }) else { return }
        _ = await recheck(connection)
    }

    /// Keep the intent of the switch the user clicked. A newer observation may
    /// already match that intent; inverting it again would undo the user's change.
    func toggle(_ connection: VPNConnection) async {
        guard !switching, !Task.isCancelled,
            let current = connections.first(where: { $0.id == connection.id })
        else { return }
        let connect = !connection.status.canDisconnect
        switching = true
        refreshGeneration += 1
        defer { finishSwitching() }
        lastError = nil
        await change(current, connect: connect)
    }

    // A client may have changed another tunnel while we were waiting. Refresh
    // the full list without making the selected switch wait for unrelated apps.
    private func finishSwitching() {
        switching = false
        Task { [weak self] in
            if self?.switching == false { await self?.refresh() }
        }
    }

    /// A scenario must recheck the clients even if the last poll looked current.
    @discardableResult
    func setActive(_ id: String?) async -> Bool {
        guard !switching, !Task.isCancelled else { return false }
        switching = true
        defer {
            if id != nil { finishSwitching() } else { switching = false }
        }
        lastError = nil
        guard await refresh() else { return false }
        if let id {
            guard let connection = connections.first(where: { $0.id == id }) else {
                lastError = String(localized: "VPN status is unknown or changing. Check the VPN app.")
                return false
            }
            return await change(connection, connect: true)
        }
        var success = true
        let targets = connections.filter { $0.status.canDisconnect || $0.status == .disconnecting }
        for connection in targets {
            guard !Task.isCancelled else { return false }
            if !(await change(connection, connect: false)) { success = false }
        }
        if !targets.isEmpty, !(await refresh()) { return false }
        if hasUnknownStatus {
            lastError = String(localized: "Some VPN states are unknown. Check their apps.")
            return false
        }
        if !success || active != nil || pending != nil {
            lastError = String(localized: "Some VPNs could not be disconnected. Check their apps.")
            return false
        }
        return true
    }

    func canLaunchThrone(_ connection: VPNConnection) -> Bool {
        guard supportsThrone(connection), let id = connection.providerBundleID else { return false }
        return connection.status == .unknown && !runningApps.contains(id)
    }

    @discardableResult
    private func change(_ connection: VPNConnection, connect: Bool) async -> Bool {
        busy.insert(connection.id)
        defer { busy.remove(connection.id) }
        let action = connection.status.change(connect: connect)
        switch action {
        case .done:
            // Other providers may have taken seconds to finish the initial
            // poll. Recheck the selected VPN before a scenario opens any URLs.
            guard connect else { return true }
            guard await recheck(connection) == .connected else {
                lastError = String(localized: "VPN status is unknown or changing. Check the VPN app.")
                return false
            }
            return true
        case .wait: return await confirm(connection, connect: connect)
        case .unavailable:
            guard connect && canLaunchThrone(connection) else {
                lastError = String(localized: "VPN status is unknown or changing. Check the VPN app.")
                return false
            }
        case .send: break
        }
        do {
            try Task.checkCancellation()
            if let bundleID = VPNApp.bundleID(fromConnectionID: connection.id) {
                guard supportsThrone(connection), let throne else {
                    lastError = String(localized: "Open the VPN app to control its connection.")
                    return false
                }
                if connect && (!isRunning(bundleID) || connection.status == .unknown) {
                    let revision = throneRevision
                    if !isRunning(bundleID) { try await launch(bundleID) }
                    let deadline = ContinuousClock.now + .seconds(10)
                    var status = VPNConnection.Status.unknown
                    repeat {
                        try Task.checkCancellation()
                        status = (try? await throne.status()) ?? .unknown
                        if status != .unknown { break }
                        try await Task.sleep(for: .milliseconds(500))
                    } while revision == throneRevision && ContinuousClock.now < deadline
                    guard revision == throneRevision, status != .unknown else { throw ThroneClient.Failure.connection }
                    runningApps.insert(bundleID)
                    // FSNT may have started its own connection when launched.
                    if status.canDisconnect { return await confirm(connection, connect: true) }
                    guard status == .disconnected else { throw ThroneClient.Failure.connection }
                }
                try await throne.setConnected(connect)
            } else if let name = Tunnelblick.configurationName(fromConnectionID: connection.id) {
                if connect { try await tunnelblick.connect(name) } else { try await tunnelblick.disconnect(name) }
            } else if connection.isSystemService {
                if connect {
                    try await controller.connect(connection.id)
                } else {
                    try await controller.disconnect(connection.id)
                }
            } else {
                throw VPNController.Failure.invalidServiceID
            }
        } catch is CancellationError {
            return false
        } catch TunnelblickController.Failure.notAuthorized {
            lastError = String(
                localized: "Allow Polka to control Tunnelblick in System Settings › Privacy & Security › Automation.")
            SystemSettings.open(.automation)
            return false
        } catch {
            lastError = String(localized: "The VPN client did not respond. Open it to check its settings.")
            log.error("VPN switch failed: \(error.localizedDescription, privacy: .private)")
            return false
        }

        return await confirm(connection, connect: connect)
    }

    // A slow third-party API must not block confirmation of another connection.
    private func confirm(_ connection: VPNConnection, connect: Bool) async -> Bool {
        let deadline = ContinuousClock.now + (connection.isTunnelblick ? .seconds(25) : .seconds(15))
        let revision = throneRevision
        while !Task.isCancelled, ContinuousClock.now < deadline {
            guard !connection.isAppManaged || revision == throneRevision else { return false }
            if await recheck(connection) == (connect ? .connected : .disconnected) { return true }
            do { try await Task.sleep(for: .milliseconds(700)) } catch { return false }
        }
        lastError = String(localized: "VPN state did not change in time. Check the VPN app.")
        return false
    }

    private func recheck(_ connection: VPNConnection) async -> VPNConnection.Status? {
        let generation = refreshGeneration
        let revision = throneRevision
        let status = await status(of: connection)
        guard !Task.isCancelled, generation == refreshGeneration,
            !connection.isAppManaged || revision == throneRevision,
            let index = connections.firstIndex(where: { $0.id == connection.id })
        else { return nil }
        var updated = connections
        updated[index] = updated[index].withStatus(status)
        publish(updated)
        return status
    }

    private func status(of connection: VPNConnection) async -> VPNConnection.Status {
        if connection.isSystemService {
            return (try? await controller.status(of: connection.id)) ?? .unknown
        }
        if connection.isTunnelblick, isRunning(Tunnelblick.bundleID) {
            let list = try? await tunnelblick.connections(timeout: .seconds(5))
            return list?.first(where: { $0.id == connection.id })?.status ?? .unknown
        }
        if supportsThrone(connection) { return (try? await throne?.status()) ?? .unknown }
        return .unknown
    }

    /// The app that owns a tunnel, found from its extension's bundle identifier
    /// (`com.vendor.app.tunnel` → `com.vendor.app`).
    func providerApp(for connection: VPNConnection) -> URL? {
        guard var id = connection.providerBundleID else { return nil }
        while !id.isEmpty {
            if let url = appURL(for: id) { return url }
            guard let dot = id.lastIndex(of: ".") else { break }
            id = String(id[..<dot])
            if id.split(separator: ".").count < 2 { break }
        }
        return nil
    }

    // MARK: Tunnelblick

    /// Asks Tunnelblick for live states while it runs; otherwise lists the
    /// installed configurations as off, without starting it.
    private func tunnelblickConnections() async -> (connections: [VPNConnection], failed: Bool, accessDenied: Bool) {
        guard appURL(for: Tunnelblick.bundleID) != nil else { return ([], false, false) }
        let running = isRunning(Tunnelblick.bundleID)
        var denied = false
        if running {
            do {
                return (try await tunnelblick.connections(), false, false)
            } catch TunnelblickController.Failure.notAuthorized {
                denied = true
            } catch {
                if !Task.isCancelled {
                    log.error("Reading Tunnelblick failed: \(error.localizedDescription, privacy: .private)")
                }
            }
        }
        let installed = await Task.detached { TunnelblickController.installedConfigurationNames() }.value
        var names = installed
        if running {
            for old in connections where old.isTunnelblick && !names.contains(old.name) { names.append(old.name) }
        }
        let list = names.map { Tunnelblick.connection(named: $0, status: running ? .unknown : .disconnected) }
        return (list, running, denied)
    }

    // MARK: App-managed clients

    /// Recognized clients that are installed, plus the ones the user added.
    var configuredApps: [VPNApp] {
        var result: [VPNApp] = []
        for entry in VPNApp.known {
            if let app = detect(names: entry.names, bundleIDs: entry.bundleIDs),
                !result.contains(where: { $0.bundleID.caseInsensitiveCompare(app.bundleID) == .orderedSame })
            {
                result.append(app)
            }
        }
        // Tunnelblick has its own, richer integration.
        for app in preferences.vpnApps
        where app.bundleID.lowercased() != Tunnelblick.bundleID
            && !result.contains(where: { $0.bundleID.caseInsensitiveCompare(app.bundleID) == .orderedSame })
        {
            result.append(app)
        }
        return result
    }

    func addApp(at url: URL) -> Bool {
        guard let bundle = Bundle(url: url), let id = bundle.bundleIdentifier, VPNApp.isValidBundleID(id),
            id != Bundle.main.bundleIdentifier
        else { return false }
        let name =
            (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? url.deletingPathExtension().lastPathComponent
        guard !preferences.vpnApps.contains(where: { $0.bundleID == id }) else { return true }
        preferences.vpnApps.append(VPNApp(bundleID: id, name: name))
        appLocations[id] = url
        Task { await refresh() }
        return true
    }

    func removeApp(_ bundleID: String) {
        preferences.vpnApps.removeAll { $0.bundleID == bundleID }
        Task { await refresh() }
    }

    func appURL(for bundleID: String) -> URL? {
        if let url = appLocations[bundleID], FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) {
            return url
        }
        let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
        if let url { appLocations[bundleID] = url }
        return url
    }

    private func detect(names: [String], bundleIDs: [String]) -> VPNApp? {
        for id in bundleIDs {
            if let url = appURL(for: id) { return VPNApp(bundleID: id, name: displayName(of: url)) }
        }
        let folders = [
            URL(filePath: "/Applications"),
            FileManager.default.homeDirectoryForCurrentUser.appending(path: "Applications"),
        ]
        for name in names {
            for folder in folders {
                let url = folder.appending(path: name + ".app")
                if let id = Bundle(url: url)?.bundleIdentifier, VPNApp.isValidBundleID(id) {
                    appLocations[id] = url
                    return VPNApp(bundleID: id, name: name)
                }
            }
        }
        return nil
    }

    private func displayName(of url: URL) -> String {
        FileManager.default.displayName(atPath: url.path(percentEncoded: false)).replacingOccurrences(
            of: ".app", with: "")
    }

    private func isRunning(_ bundleID: String) -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
    }

    /// Only the client's authenticated API establishes its connection state.
    private func appConnections() async -> (connections: [VPNConnection], running: Set<String>) {
        let apps = configuredApps
        let running = Set(apps.map(\.bundleID).filter { isRunning($0) })
        var list: [VPNConnection] = []
        for app in apps {
            var status: VPNConnection.Status = .unknown
            if app.bundleID.lowercased() == "moe.throne.macosx", let throne {
                status = (try? await throne.status()) ?? .unknown
            }
            list.append(
                VPNConnection(
                    id: app.id, name: app.name, status: status, isEnabled: true, providerBundleID: app.bundleID))
        }
        return (list, running)
    }

    private func launch(_ bundleID: String) async throws {
        guard let url = appURL(for: bundleID),
            Bundle(url: url)?.bundleIdentifier?.caseInsensitiveCompare(bundleID) == .orderedSame
        else { throw CocoaError(.fileNoSuchFile) }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.addsToRecentItems = false
        _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
    }
}

private extension VPNConnection {
    func withStatus(_ status: Status) -> VPNConnection {
        VPNConnection(id: id, name: name, status: status, isEnabled: isEnabled, providerBundleID: providerBundleID)
    }
}
