import Foundation

/// All shelves and their tabs. A value type: every change goes through a method
/// here so the invariants (unique URLs per group, at least one group) hold.
public struct Library: Codable, Equatable, Sendable {
    public enum GroupOrder: String, Codable, CaseIterable, Sendable {
        case manual
        case name
        case recentlyChanged
        case newestFirst
        case size
    }

    public struct AddResult: Equatable, Sendable {
        public var added: [SavedTab] = []
        public var duplicates: [URL] = []

        public init() {}
    }

    public static let currentVersion = 2

    public var version: Int
    public var groups: [TabGroup]
    public var groupOrder: GroupOrder
    public var lastUsedGroupID: UUID?

    public init(groups: [TabGroup] = [], groupOrder: GroupOrder = .manual) {
        self.version = Self.currentVersion
        self.groups = groups
        self.groupOrder = groupOrder
        ensureInbox()
    }

    // MARK: Queries

    public var orderedGroups: [TabGroup] {
        visibleGroups(collapsed: [])
    }

    /// Build the tree once. An explicit stack keeps deeply nested imports off
    /// the call stack, and a collapsed parent hides the whole subtree.
    public func visibleGroups(collapsed: Set<UUID>) -> [TabGroup] {
        var result = groups
        switch groupOrder {
        case .manual:
            break
        case .name:
            result.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        case .recentlyChanged:
            result.sort { $0.updatedAt > $1.updatedAt }
        case .newestFirst:
            result.sort { $0.createdAt > $1.createdAt }
        case .size:
            result.sort { $0.tabs.count > $1.tabs.count }
        }
        let children = Dictionary(grouping: result.filter(\.isPinned) + result.filter { !$0.isPinned }, by: \.parentID)
        var ordered: [TabGroup] = []
        var visited = Set<UUID>()
        var pending = (children[nil] ?? []).reversed().map { (group: $0, hidden: false) }
        while let (group, hidden) = pending.popLast() {
            guard visited.insert(group.id).inserted else { continue }
            if !hidden { ordered.append(group) }
            let hideChildren = hidden || collapsed.contains(group.id)
            for child in (children[group.id] ?? []).reversed() {
                pending.append((child, hideChildren))
            }
        }
        // Preserve orphaned groups rather than hiding them.
        for group in result where visited.insert(group.id).inserted { ordered.append(group) }
        return ordered
    }

    public var defaultGroupID: UUID {
        if let id = lastUsedGroupID, groups.contains(where: { $0.id == id }) { return id }
        return groups[0].id
    }

    public func group(_ id: UUID) -> TabGroup? {
        groups.first { $0.id == id }
    }

    public func groups(containing url: URL) -> [TabGroup] {
        groups.filter { $0.contains(url) }
    }

    public func search(_ query: String) -> [(group: TabGroup, tabs: [SavedTab])] {
        let terms = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard !terms.isEmpty else { return orderedGroups.map { (group: $0, tabs: $0.sortedTabs) } }
        return orderedGroups.compactMap { group in
            let matches = group.sortedTabs.filter { tab in
                let haystack = [tab.displayTitle, tab.url.absoluteString, tab.note, group.name]
                    .joined(separator: " ")
                    .lowercased()
                return terms.allSatisfy { haystack.contains($0) }
            }
            return matches.isEmpty ? nil : (group: group, tabs: matches)
        }
    }

    // MARK: Groups

    @discardableResult
    public mutating func createGroup(named name: String, color: GroupColor? = nil, parentID: UUID? = nil) -> TabGroup {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let palette = GroupColor.allCases
        var group = TabGroup(
            name: trimmed.isEmpty ? "Untitled" : String(trimmed.prefix(80)),
            color: color ?? palette[groups.count % palette.count]
        )
        if let parentID, groups.contains(where: { $0.id == parentID }) { group.parentID = parentID }
        groups.insert(group, at: 0)
        lastUsedGroupID = group.id
        return group
    }

    public mutating func updateGroup(_ id: UUID, _ change: (inout TabGroup) -> Void) {
        guard let index = groups.firstIndex(where: { $0.id == id }) else { return }
        change(&groups[index])
        groups[index].name = String(groups[index].name.prefix(80))
        groups[index].updatedAt = .now
    }

    public mutating func deleteGroup(_ id: UUID) {
        let parent = groups.first { $0.id == id }?.parentID
        for index in groups.indices where groups[index].parentID == id { groups[index].parentID = parent }
        groups.removeAll { $0.id == id }
        ensureInbox()
    }

    /// Moves a group before or after another one, switching to manual order.
    public mutating func moveGroup(_ id: UUID, relativeTo targetID: UUID, after: Bool) {
        guard id != targetID, let neighbor = group(targetID), canMove(id, under: neighbor.parentID) else { return }
        if groupOrder != .manual {
            groups = orderedGroups
            groupOrder = .manual
        }
        guard let from = groups.firstIndex(where: { $0.id == id }) else { return }
        var moving = groups.remove(at: from)
        guard let target = groups.firstIndex(where: { $0.id == targetID }) else {
            groups.insert(moving, at: from)
            return
        }
        moving.isPinned = neighbor.isPinned
        moving.parentID = neighbor.parentID
        groups.insert(moving, at: after ? target + 1 : target)
    }

    private func canMove(_ id: UUID, under parentID: UUID?) -> Bool {
        guard group(id) != nil else { return false }
        var ancestor = parentID
        var seen: Set<UUID> = [id]
        while let current = ancestor {
            guard seen.insert(current).inserted, let parent = group(current) else { return false }
            ancestor = parent.parentID
        }
        return true
    }

    /// Nests a group without separating it from its descendants.
    public mutating func moveGroup(_ id: UUID, into parentID: UUID) {
        guard canMove(id, under: parentID) else { return }
        if groupOrder != .manual {
            groups = orderedGroups
            groupOrder = .manual
        }
        guard let index = groups.firstIndex(where: { $0.id == id }) else { return }
        var moving = groups.remove(at: index)
        moving.parentID = parentID
        groups.append(moving)
    }

    // MARK: Tabs

    @discardableResult
    public mutating func add(_ pages: [PageReference], to groupID: UUID, at position: Int? = nil) -> AddResult {
        guard let index = groups.firstIndex(where: { $0.id == groupID }) else { return AddResult() }
        var result = AddResult()
        var known = Set(groups[index].tabs.map { URLNormalizer.identity(of: $0.url) })
        var insertAt = position.map { min(max(0, $0), groups[index].tabs.count) } ?? groups[index].tabs.count

        for page in pages where URLNormalizer.isSavable(page.url) {
            let url = URLNormalizer.pathForm(of: page.url)
            let key = URLNormalizer.identity(of: url)
            guard known.insert(key).inserted else {
                result.duplicates.append(url)
                continue
            }
            let tab = SavedTab(title: String(page.title.prefix(300)), url: url)
            groups[index].tabs.insert(tab, at: insertAt)
            insertAt += 1
            result.added.append(tab)
        }

        if !result.added.isEmpty { groups[index].updatedAt = .now }
        lastUsedGroupID = groupID
        return result
    }

    public mutating func updateTab(_ tabID: UUID, _ change: (inout SavedTab) -> Void) {
        for g in groups.indices {
            if let t = groups[g].tabs.firstIndex(where: { $0.id == tabID }) {
                change(&groups[g].tabs[t])
                groups[g].updatedAt = .now
                return
            }
        }
    }

    public mutating func removeTab(_ tabID: UUID) {
        for g in groups.indices {
            let before = groups[g].tabs.count
            groups[g].tabs.removeAll { $0.id == tabID }
            if groups[g].tabs.count != before { groups[g].updatedAt = .now }
        }
    }

    /// Moves a tab into `groupID`. Inside its own group this reorders and switches
    /// the group to manual order. A duplicate in the destination leaves the
    /// original untouched so its title and note cannot be lost.
    public mutating func moveTab(_ tabID: UUID, to groupID: UUID, before targetTabID: UUID? = nil) {
        guard
            targetTabID != tabID,
            let source = groups.firstIndex(where: { $0.tabs.contains { $0.id == tabID } }),
            let destination = groups.firstIndex(where: { $0.id == groupID }),
            let from = groups[source].tabs.firstIndex(where: { $0.id == tabID })
        else { return }

        if source == destination, groups[destination].sortOrder != .manual {
            groups[destination].tabs = groups[destination].sortedTabs
            groups[destination].sortOrder = .manual
        }
        let current = groups[source].tabs.firstIndex(where: { $0.id == tabID }) ?? from
        if source != destination, groups[destination].contains(groups[source].tabs[current].url) { return }
        let tab = groups[source].tabs.remove(at: current)
        let insertAt =
            targetTabID.flatMap { id in groups[destination].tabs.firstIndex { $0.id == id } }
            ?? groups[destination].tabs.count
        groups[destination].tabs.insert(tab, at: insertAt)
        groups[source].updatedAt = .now
        groups[destination].updatedAt = .now
    }

    public mutating func markOpened(_ tabIDs: [UUID], at date: Date = .now) {
        let ids = Set(tabIDs)
        for g in groups.indices {
            for t in groups[g].tabs.indices where ids.contains(groups[g].tabs[t].id) {
                groups[g].tabs[t].lastOpenedAt = date
            }
        }
    }

    // MARK: Invariants

    private mutating func ensureInbox() {
        if groups.isEmpty {
            groups = [TabGroup(name: "Inbox", color: .blue)]
        }
        if let id = lastUsedGroupID, !groups.contains(where: { $0.id == id }) {
            lastUsedGroupID = nil
        }
    }

    /// Re-applies invariants after decoding data that may come from an older
    /// version or from an edited file.
    public mutating func repair() {
        version = Self.currentVersion
        // Do not discard entries while loading: duplicates may have different
        // titles or notes, and a later release may understand an old URL.
        ensureInbox()
        var indexes: [UUID: Int] = [:]
        var tabs = Set<UUID>()
        for index in groups.indices {
            if indexes[groups[index].id] != nil { groups[index].id = UUID() }
            indexes[groups[index].id] = index
            for tab in groups[index].tabs.indices {
                if !tabs.insert(groups[index].tabs[tab].id).inserted {
                    groups[index].tabs[tab].id = UUID()
                    tabs.insert(groups[index].tabs[tab].id)
                }
            }
        }
        // A broken reference or a cycle needs just one edge removed. Keep the
        // other parent links and all tabs, even in a partially edited file.
        var checked = Set<Int>()
        for start in groups.indices where !checked.contains(start) {
            var chain: Set<Int> = [start]
            var index = start
            while let parentID = groups[index].parentID {
                guard let parent = indexes[parentID], chain.insert(parent).inserted else {
                    groups[index].parentID = nil
                    break
                }
                if checked.contains(parent) { break }
                index = parent
            }
            checked.formUnion(chain)
        }
    }
}

/// A page coming from a browser, a paste or a drop, before it becomes a `SavedTab`.
public struct PageReference: Hashable, Sendable {
    public var url: URL
    public var title: String

    public init(url: URL, title: String = "") {
        self.url = url
        self.title = title
    }
}
