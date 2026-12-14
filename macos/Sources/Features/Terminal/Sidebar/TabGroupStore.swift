import Cocoa
import Combine

/// Stores collapsible tab groups per window tab group and tracks group membership
/// without strong references to `NSWindow` or `NSWindowTabGroup` (zero retain cycles).
@MainActor
final class TabGroupStore: ObservableObject {
    static let shared = TabGroupStore()

    struct TabGroup: Identifiable, Equatable {
        let id: UUID
        var name: String
        var color: TerminalTabColor
        var isCollapsed: Bool
    }

    private final class GroupBucket {
        weak var tabGroup: NSWindowTabGroup?
        weak var fallbackWindow: NSWindow?
        var groups: [TabGroup]

        init(tabGroup: NSWindowTabGroup?, fallbackWindow: NSWindow?, groups: [TabGroup] = []) {
            self.tabGroup = tabGroup
            self.fallbackWindow = fallbackWindow
            self.groups = groups
        }

        var isOrphaned: Bool {
            if let tabGroup {
                return tabGroup.windows.isEmpty
            }
            return fallbackWindow == nil
        }
    }

    private var buckets: [ObjectIdentifier: GroupBucket] = [:]
    private var windowGroups: [ObjectIdentifier: UUID] = [:]

    @Published private(set) var version: UInt64 = 0

    private var observers: [NSObjectProtocol] = []

    init(observeNotifications: Bool = true) {
        guard observeNotifications else { return }

        let willClose = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                guard let self, let w = notification.object as? NSWindow else { return }
                self.windowGroups.removeValue(forKey: ObjectIdentifier(w))
                DispatchQueue.main.async { [weak self] in
                    self?.pruneEmptyBuckets()
                }
            }
        }
        observers.append(willClose)
    }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    // MARK: - Queries

    static func groupKey(for window: NSWindow) -> ObjectIdentifier {
        window.tabGroup.map(ObjectIdentifier.init) ?? ObjectIdentifier(window)
    }

    func groups(for key: ObjectIdentifier) -> [TabGroup] {
        buckets[key]?.groups ?? []
    }

    func groups(for window: NSWindow) -> [TabGroup] {
        groups(for: Self.groupKey(for: window))
    }

    func groupId(forWindow wid: ObjectIdentifier) -> UUID? {
        windowGroups[wid]
    }

    // MARK: - Mutations

    @discardableResult
    func createGroup(
        name: String,
        color: TerminalTabColor = .blue,
        in window: NSWindow
    ) -> TabGroup {
        let key = Self.groupKey(for: window)
        let cleanedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = cleanedName.isEmpty ? "Group \(groups(for: key).count + 1)" : cleanedName
        let group = TabGroup(id: UUID(), name: finalName, color: color, isCollapsed: false)

        if let bucket = buckets[key] {
            bucket.tabGroup = window.tabGroup
            bucket.fallbackWindow = window.tabGroup == nil ? window : nil
            bucket.groups.append(group)
        } else {
            buckets[key] = GroupBucket(
                tabGroup: window.tabGroup,
                fallbackWindow: window.tabGroup == nil ? window : nil,
                groups: [group]
            )
        }
        version &+= 1
        return group
    }

    @discardableResult
    func createGroupForTesting(
        name: String,
        color: TerminalTabColor = .blue,
        key: ObjectIdentifier
    ) -> TabGroup {
        let cleanedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = cleanedName.isEmpty ? "Group \(groups(for: key).count + 1)" : cleanedName
        let group = TabGroup(id: UUID(), name: finalName, color: color, isCollapsed: false)
        if let bucket = buckets[key] {
            bucket.groups.append(group)
        } else {
            buckets[key] = GroupBucket(tabGroup: nil, fallbackWindow: nil, groups: [group])
        }
        version &+= 1
        return group
    }

    func renameGroup(id: UUID, to name: String, in key: ObjectIdentifier) {
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty,
              let bucket = buckets[key],
              let idx = bucket.groups.firstIndex(where: { $0.id == id }) else {
            return
        }
        bucket.groups[idx].name = cleaned
        version &+= 1
    }

    func renameGroup(id: UUID, to name: String, in window: NSWindow) {
        renameGroup(id: id, to: name, in: Self.groupKey(for: window))
    }

    func setGroupColor(id: UUID, to color: TerminalTabColor, in key: ObjectIdentifier) {
        guard let bucket = buckets[key],
              let idx = bucket.groups.firstIndex(where: { $0.id == id }) else {
            return
        }
        bucket.groups[idx].color = color
        version &+= 1
    }

    func setGroupColor(id: UUID, to color: TerminalTabColor, in window: NSWindow) {
        setGroupColor(id: id, to: color, in: Self.groupKey(for: window))
    }

    func toggleCollapse(groupId: UUID, in key: ObjectIdentifier) {
        guard let bucket = buckets[key],
              let idx = bucket.groups.firstIndex(where: { $0.id == groupId }) else {
            return
        }
        bucket.groups[idx].isCollapsed.toggle()
        version &+= 1
    }

    func toggleCollapse(groupId: UUID, in window: NSWindow) {
        toggleCollapse(groupId: groupId, in: Self.groupKey(for: window))
    }

    func assign(windowID: ObjectIdentifier, to groupId: UUID?) {
        if let groupId {
            windowGroups[windowID] = groupId
        } else {
            windowGroups.removeValue(forKey: windowID)
        }
        version &+= 1
    }

    func deleteGroup(id: UUID, in key: ObjectIdentifier) {
        guard let bucket = buckets[key] else { return }
        bucket.groups.removeAll { $0.id == id }
        if bucket.groups.isEmpty {
            buckets.removeValue(forKey: key)
        }
        let assignedWindows = windowGroups.compactMap { wid, gid in gid == id ? wid : nil }
        for wid in assignedWindows {
            windowGroups.removeValue(forKey: wid)
        }
        TabHibernationStore.shared.clearGroup(groupId: id, in: key)
        version &+= 1
    }

    func deleteGroup(id: UUID, in window: NSWindow) {
        deleteGroup(id: id, in: Self.groupKey(for: window))
    }

    func pruneEmptyBuckets() {
        let keysToRemove = buckets.compactMap { key, bucket -> ObjectIdentifier? in
            (bucket.isOrphaned || bucket.groups.isEmpty) ? key : nil
        }
        guard !keysToRemove.isEmpty else { return }
        var removedGroupIDs: Set<UUID> = []
        for key in keysToRemove {
            if let groups = buckets.removeValue(forKey: key)?.groups {
                removedGroupIDs.formUnion(groups.map(\.id))
            }
        }
        if !removedGroupIDs.isEmpty {
            let orphanedWindows = windowGroups.compactMap { wid, gid in
                removedGroupIDs.contains(gid) ? wid : nil
            }
            for wid in orphanedWindows {
                windowGroups.removeValue(forKey: wid)
            }
        }
        version &+= 1
    }
}
