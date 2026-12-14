import Cocoa
import Combine

/// Observes the tab group of a window and publishes tab metadata for the sidebar.
@MainActor
class SidebarTabManager: ObservableObject {
    struct TabItem: Identifiable, Equatable {
        let id: ObjectIdentifier
        let title: String
        let pwd: String?
        let gitBranch: String?
        let surfaceId: UUID?
        let statusEntries: [TabMetadataStore.StatusEntry]
        let isSelected: Bool
        let needsAttention: Bool
        let tabColor: TerminalTabColor
        let paneCount: Int
        let isPinned: Bool
        let groupId: UUID?
        weak var window: NSWindow?

        /// The last path component of the pwd, for compact display.
        var directoryName: String? {
            guard let pwd, !pwd.isEmpty else { return nil }
            return (pwd as NSString).lastPathComponent
        }

        /// Title with bell emoji stripped (the sidebar uses its own attention indicator).
        var displayTitle: String {
            let bellPrefix = "\u{1F514} "
            return title.hasPrefix(bellPrefix) ? String(title.dropFirst(bellPrefix.count)) : title
        }

        static func == (lhs: TabItem, rhs: TabItem) -> Bool {
            lhs.id == rhs.id && lhs.title == rhs.title && lhs.isSelected == rhs.isSelected
                && lhs.pwd == rhs.pwd && lhs.gitBranch == rhs.gitBranch
                && lhs.surfaceId == rhs.surfaceId
                && lhs.statusEntries == rhs.statusEntries
                && lhs.needsAttention == rhs.needsAttention
                && lhs.tabColor == rhs.tabColor
                && lhs.paneCount == rhs.paneCount
                && lhs.isPinned == rhs.isPinned
                && lhs.groupId == rhs.groupId
        }
    }

    @Published var tabs: [TabItem] = []
    @Published var hibernatedTabs: [TabHibernationStore.HibernatedTab] = []
    @Published var tabGroups: [TabGroupStore.TabGroup] = []

    /// True between a drop and the deferred window reorder; `refresh()`
    /// skips while set so the still-old window order can't snap the list
    /// back for a frame.
    private var isCommittingDrag = false

    /// Windows that need attention, cleared when the tab is selected.
    private var attentionWindows: Set<ObjectIdentifier> = []

    /// Whether bells should trigger the sidebar attention indicator.
    /// Derived from `bell-features` containing `attention`.
    private let bellTriggersAttention: Bool

    private weak var window: NSWindow?
    private var observers: [NSObjectProtocol] = []
    private var cancellables: Set<AnyCancellable> = []
    private var timer: Timer?

    init(window: NSWindow, bellTriggersAttention: Bool = true) {
        self.window = window
        self.bellTriggersAttention = bellTriggersAttention
        setupObservers()
        refresh()
    }

    deinit {
        timer?.invalidate()
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        cancellables.removeAll()
    }

    func invalidate() {
        timer?.invalidate()
        timer = nil
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
        cancellables.removeAll()
        tabs = []
        hibernatedTabs = []
        tabGroups = []
    }

    private func setupObservers() {
        let center = NotificationCenter.default

        let titleObserver = center.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in self?.refresh() }
        observers.append(titleObserver)

        let resignObserver = center.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in self?.refresh() }
        observers.append(resignObserver)

        // Bell: respect bell-features config
        if bellTriggersAttention {
            let bellObserver = center.addObserver(
                forName: .terminalWindowBellDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                guard let self,
                      let controller = notification.object as? BaseTerminalController,
                      let w = controller.window else { return }
                let hasBell = notification.userInfo?[Notification.Name.terminalWindowHasBellKey] as? Bool ?? false
                if hasBell {
                    self.markAttention(window: w)
                } else {
                    self.clearAttention(for: ObjectIdentifier(w))
                    self.refresh()
                }
            }
            observers.append(bellObserver)
        }

        // Desktop notifications (OSC 9/99, command completion): always trigger attention
        let desktopNotifObserver = center.addObserver(
            forName: .ghosttyDesktopNotificationDidFire,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self,
                  let surfaceView = notification.object as? Ghostty.SurfaceView,
                  let w = surfaceView.window else { return }
            self.markAttention(window: w)
        }
        observers.append(desktopNotifObserver)

        // IPC notifications (tab.notify command): trigger attention
        let ipcNotifObserver = center.addObserver(
            forName: .ghosttyIPCNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self,
                  let w = notification.object as? NSWindow else { return }
            self.markAttention(window: w)
        }
        observers.append(ipcNotifObserver)

        // Hibernation & tab group store updates
        TabHibernationStore.shared.$version
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.refresh()
            }
            .store(in: &cancellables)

        TabGroupStore.shared.$version
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.refresh()
            }
            .store(in: &cancellables)

        // Poll periodically only when this tab's window is the active/selected one
        // in its tab group, avoiding background CPU/disk polling across hidden tabs.
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self,
                  let window = self.window,
                  window === (window.tabGroup?.selectedWindow ?? window) else { return }
            self.refresh()
        }
    }

    // MARK: - Attention

    private func markAttention(window w: NSWindow) {
        // Don't mark attention for the currently selected tab — the user can already see it.
        let selected = window?.tabGroup?.selectedWindow ?? window
        guard w !== selected else { return }
        attentionWindows.insert(ObjectIdentifier(w))
        refresh()
    }

    private func clearAttention(for id: ObjectIdentifier) {
        attentionWindows.remove(id)
    }

    // MARK: - Git Branch

    private static var gitBranchCache: [String: (branch: String?, updatedAt: Date)] = [:]
    private static let gitBranchCacheTTL: TimeInterval = 3.0

    /// Read the git branch from .git/HEAD in the given directory.
    /// Walks up to find the repo root (supports subdirectories), cached briefly
    /// to avoid repeated filesystem walks on every 0.5s refresh tick.
    static func gitBranch(at pwd: String) -> String? {
        let now = Date()
        if let cached = gitBranchCache[pwd],
           now.timeIntervalSince(cached.updatedAt) < gitBranchCacheTTL {
            return cached.branch
        }

        var dir = pwd
        var resolved: String?
        while dir != "/" && !dir.isEmpty {
            let headPath = (dir as NSString).appendingPathComponent(".git/HEAD")
            if let contents = try? String(contentsOfFile: headPath, encoding: .utf8) {
                let prefix = "ref: refs/heads/"
                if contents.hasPrefix(prefix) {
                    resolved = contents.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
                }
                break
            }
            dir = (dir as NSString).deletingLastPathComponent
        }

        if gitBranchCache.count >= 64 {
            gitBranchCache.removeAll(keepingCapacity: true)
        }
        gitBranchCache[pwd] = (resolved, now)
        return resolved
    }

    // MARK: - Refresh

    func refresh() {
        guard let window, !isCommittingDrag else { return }

        let tabWindows: [NSWindow]
        if let tabbedWindows = window.tabbedWindows, !tabbedWindows.isEmpty {
            tabWindows = tabbedWindows
        } else {
            tabWindows = [window]
        }

        let selectedWindow = window.tabGroup?.selectedWindow ?? window
        let metadataStore = TabMetadataStore.shared
        let hibernationStore = TabHibernationStore.shared
        let groupStore = TabGroupStore.shared

        let liveWindows = tabWindows.filter { !hibernationStore.isHibernating(ObjectIdentifier($0)) }
        let liveWindowIDs = Set(liveWindows.map(ObjectIdentifier.init))
        attentionWindows.formIntersection(liveWindowIDs)

        let newTabs = liveWindows.map { w -> TabItem in
            let controller = w.windowController as? BaseTerminalController
            let surface = controller?.focusedSurface
            let wid = ObjectIdentifier(w)
            let sid = surface?.id
            let pwd = surface?.pwd
            let entries = sid.map { metadataStore.statusEntries(for: $0) } ?? []
            let branch = pwd.flatMap { Self.gitBranch(at: $0) }
            let color = (w as? TerminalWindow)?.tabColor ?? .none
            let paneCount = max(1, controller?.surfaceTree.reduce(0) { count, _ in count + 1 } ?? 1)
            let isPinned = hibernationStore.isPinned(wid)
            let groupId = groupStore.groupId(forWindow: wid)

            return TabItem(
                id: wid,
                title: w.title,
                pwd: pwd,
                gitBranch: branch,
                surfaceId: sid,
                statusEntries: entries,
                isSelected: w === selectedWindow,
                needsAttention: attentionWindows.contains(wid) && w !== selectedWindow,
                tabColor: color,
                paneCount: paneCount,
                isPinned: isPinned,
                groupId: groupId,
                window: w
            )
        }

        if newTabs != tabs {
            tabs = newTabs
        }

        let newHibernated = hibernationStore.hibernatedTabs(for: window)
        if newHibernated != hibernatedTabs {
            hibernatedTabs = newHibernated
        }

        let newGroups = groupStore.groups(for: window)
        if newGroups != tabGroups {
            tabGroups = newGroups
        }
    }

    // MARK: - Tab Actions

    func newTab() {
        (window?.windowController as? TerminalController)?.newTab(nil)
    }

    func selectTab(_ tab: TabItem) {
        guard let w = tab.window else { return }
        clearAttention(for: tab.id)
        w.makeKeyAndOrderFront(nil)
    }

    func setTabColor(_ color: TerminalTabColor, for tab: TabItem) {
        guard let w = tab.window else { return }
        (w as? TerminalWindow)?.tabColor = color
        refresh()
    }

    func closeTab(_ tab: TabItem) {
        guard let controller = tab.window?.windowController as? TerminalController else { return }
        controller.closeTab(nil)
    }

    func renameTab(_ tab: TabItem, to newTitle: String) {
        guard let controller = tab.window?.windowController as? BaseTerminalController else { return }
        controller.titleOverride = newTitle.isEmpty ? nil : newTitle
        refresh()
    }

    func promptRenameTab(_ tab: TabItem) {
        guard let controller = tab.window?.windowController as? BaseTerminalController else { return }
        controller.promptTabTitle()
    }

    // MARK: - Hibernation Actions

    func hibernateTab(_ tab: TabItem) {
        guard let w = tab.window else { return }
        clearAttention(for: tab.id)
        _ = TabHibernationStore.hibernateWindow(w)
        refresh()
    }

    func hibernateOtherTabs(_ tab: TabItem) {
        guard let window else { return }
        let tabWindows: [NSWindow]
        if let tabbedWindows = window.tabbedWindows, !tabbedWindows.isEmpty {
            tabWindows = tabbedWindows
        } else {
            return
        }
        let store = TabHibernationStore.shared
        for w in tabWindows {
            let wid = ObjectIdentifier(w)
            guard wid != tab.id, !store.isPinned(wid) else { continue }
            clearAttention(for: wid)
            _ = TabHibernationStore.hibernateWindow(w)
        }
        refresh()
    }

    func wakeHibernatedTab(_ hibernated: TabHibernationStore.HibernatedTab) {
        guard let window else { return }
        _ = TabHibernationStore.wakeTab(hibernated, in: window)
        refresh()
    }

    func wakeAllHibernatedTabs() {
        guard let window else { return }
        for hibernated in hibernatedTabs {
            _ = TabHibernationStore.wakeTab(hibernated, in: window)
        }
        refresh()
    }

    func discardHibernatedTab(_ hibernated: TabHibernationStore.HibernatedTab) {
        guard let window else { return }
        TabHibernationStore.shared.remove(id: hibernated.id, from: TabHibernationStore.groupKey(for: window))
        refresh()
    }

    func discardAllHibernatedTabs() {
        guard let window else { return }
        TabHibernationStore.shared.removeAll(for: TabHibernationStore.groupKey(for: window))
        refresh()
    }

    func togglePin(_ tab: TabItem) {
        TabHibernationStore.shared.togglePin(tab.id)
        refresh()
    }

    // MARK: - Tab Group Actions

    @discardableResult
    func createGroup(
        name: String,
        color: TerminalTabColor = .blue,
        initialTab: TabItem? = nil
    ) -> TabGroupStore.TabGroup? {
        guard let window else { return nil }
        let group = TabGroupStore.shared.createGroup(name: name, color: color, in: window)
        if let initialTab {
            TabGroupStore.shared.assign(windowID: initialTab.id, to: group.id)
        }
        refresh()
        return group
    }

    func promptCreateGroup(for tab: TabItem? = nil) {
        guard let window else { return }
        let defaultName = tab.flatMap { $0.directoryName } ?? "Group \(tabGroups.count + 1)"
        guard let entered = promptTextInput(
            title: "New Tab Group",
            message: "Name this group to organize, hibernate, or split its tabs together.",
            placeholder: "Group name",
            initialValue: defaultName,
            confirmTitle: "Create Group"
        ) else { return }

        let palette: [TerminalTabColor] = [.blue, .purple, .green, .orange, .teal, .pink]
        let color = tab?.tabColor != .none ? (tab?.tabColor ?? .blue) : palette[tabGroups.count % palette.count]
        _ = createGroup(name: entered, color: color, initialTab: tab)
    }

    func promptRenameGroup(_ group: TabGroupStore.TabGroup) {
        guard let window else { return }
        guard let entered = promptTextInput(
            title: "Rename Tab Group",
            message: "Enter a new name for \"\(group.name)\".",
            placeholder: "Group name",
            initialValue: group.name,
            confirmTitle: "Rename"
        ) else { return }

        TabGroupStore.shared.renameGroup(id: group.id, to: entered, in: window)
        refresh()
    }

    func assignTab(_ tab: TabItem, toGroup groupId: UUID?) {
        TabGroupStore.shared.assign(windowID: tab.id, to: groupId)
        refresh()
    }

    func ungroupTab(_ tab: TabItem) {
        assignTab(tab, toGroup: nil)
    }

    func toggleGroupCollapse(_ group: TabGroupStore.TabGroup) {
        guard let window else { return }
        TabGroupStore.shared.toggleCollapse(groupId: group.id, in: window)
        refresh()
    }

    func setGroupColor(_ color: TerminalTabColor, for group: TabGroupStore.TabGroup) {
        guard let window else { return }
        TabGroupStore.shared.setGroupColor(id: group.id, to: color, in: window)
        refresh()
    }

    func ungroupAll(in group: TabGroupStore.TabGroup) {
        guard let window else { return }
        TabGroupStore.shared.deleteGroup(id: group.id, in: window)
        refresh()
    }

    func hibernateGroup(_ group: TabGroupStore.TabGroup) {
        let groupTabs = tabs.filter { $0.groupId == group.id }
        guard !groupTabs.isEmpty else { return }

        var remainingLive = tabs.count
        // Never hibernate the very last live tab in the window.
        for tab in groupTabs {
            guard remainingLive > 1, let w = tab.window else { break }
            clearAttention(for: tab.id)
            if TabHibernationStore.hibernateWindow(w) {
                remainingLive -= 1
            }
        }
        refresh()
    }

    func wakeGroup(_ group: TabGroupStore.TabGroup) {
        guard let window else { return }
        let sleepingInGroup = hibernatedTabs.filter { $0.groupId == group.id }
        for hibernated in sleepingInGroup {
            _ = TabHibernationStore.wakeTab(hibernated, in: window)
        }
        refresh()
    }

    private func promptTextInput(
        title: String,
        message: String,
        placeholder: String,
        initialValue: String,
        confirmTitle: String
    ) -> String? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: confirmTitle)
        alert.addButton(withTitle: "Cancel")

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.placeholderString = placeholder
        field.stringValue = initialValue
        alert.accessoryView = field
        alert.window.initialFirstResponder = field

        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let trimmed = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    func closeOtherTabs(_ tab: TabItem) {
        guard let window else { return }
        let tabWindows: [NSWindow]
        if let tabbedWindows = window.tabbedWindows, !tabbedWindows.isEmpty {
            tabWindows = tabbedWindows
        } else {
            return
        }
        for w in tabWindows where ObjectIdentifier(w) != tab.id {
            if let controller = w.windowController as? TerminalController {
                controller.closeTab(nil)
            }
        }
    }

    // MARK: - Moving Between Windows

    struct SplitDropTarget {
        let hostWindow: NSWindow
        let destinationSurface: Ghostty.SurfaceView
        let zone: TerminalSplitDropZone
        let highlightRectInScreen: NSRect
    }

    /// Finds a visible terminal pane under `screenPoint` (excluding `tab`'s own window)
    /// and computes the half-pane highlight rect for drag-to-split.
    func splitDropTarget(for tab: TabItem, at screenPoint: NSPoint) -> SplitDropTarget? {
        guard let sourceWindow = tab.window else { return nil }

        for w in NSApp.orderedWindows {
            guard let destWindow = w as? TerminalWindow,
                  destWindow.isVisible,
                  destWindow.frame.contains(screenPoint) else {
                continue
            }
            guard destWindow !== sourceWindow,
                  let destController = destWindow.windowController as? TerminalController else {
                return nil
            }

            for surface in destController.surfaceTree {
                guard surface.window === destWindow else { continue }
                let rectInWindow = surface.convert(surface.bounds, to: nil)
                let rectInScreen = destWindow.convertToScreen(rectInWindow)
                guard rectInScreen.contains(screenPoint),
                      rectInScreen.width > 16,
                      rectInScreen.height > 16 else {
                    continue
                }

                // TerminalSplitDropZone uses top-down coordinates; AppKit screen coords are bottom-up.
                let localPoint = CGPoint(
                    x: screenPoint.x - rectInScreen.minX,
                    y: rectInScreen.maxY - screenPoint.y
                )
                let zone = TerminalSplitDropZone.calculate(at: localPoint, in: rectInScreen.size)
                let highlightRect: NSRect
                switch zone {
                case .left:
                    highlightRect = NSRect(
                        x: rectInScreen.minX,
                        y: rectInScreen.minY,
                        width: rectInScreen.width / 2,
                        height: rectInScreen.height
                    )
                case .right:
                    highlightRect = NSRect(
                        x: rectInScreen.minX + rectInScreen.width / 2,
                        y: rectInScreen.minY,
                        width: rectInScreen.width / 2,
                        height: rectInScreen.height
                    )
                case .top:
                    highlightRect = NSRect(
                        x: rectInScreen.minX,
                        y: rectInScreen.minY + rectInScreen.height / 2,
                        width: rectInScreen.width,
                        height: rectInScreen.height / 2
                    )
                case .bottom:
                    highlightRect = NSRect(
                        x: rectInScreen.minX,
                        y: rectInScreen.minY,
                        width: rectInScreen.width,
                        height: rectInScreen.height / 2
                    )
                }

                return SplitDropTarget(
                    hostWindow: destWindow,
                    destinationSurface: surface,
                    zone: zone,
                    highlightRectInScreen: highlightRect
                )
            }
            return nil
        }
        return nil
    }

    /// Moves a sidebar tab's live surface tree into a split pane of `target.hostWindow`
    /// without killing any running shell or AI agent process.
    func dropTabIntoSplit(_ tab: TabItem, target: SplitDropTarget) {
        guard let sourceWindow = tab.window,
              sourceWindow !== target.hostWindow,
              let sourceController = sourceWindow.windowController as? TerminalController,
              let destController = target.hostWindow.windowController as? TerminalController,
              let destNode = destController.surfaceTree.root?.node(view: target.destinationSurface) else {
            return
        }

        let detachedTree = sourceController.detachSurfaceTreeForTransfer()
        guard let sourceRoot = detachedTree.root else { return }

        let combinedNode: SplitTree<Ghostty.SurfaceView>.Node
        switch target.zone {
        case .left:
            combinedNode = .split(.init(
                direction: .horizontal,
                ratio: 0.5,
                left: sourceRoot,
                right: .leaf(view: target.destinationSurface)
            ))
        case .right:
            combinedNode = .split(.init(
                direction: .horizontal,
                ratio: 0.5,
                left: .leaf(view: target.destinationSurface),
                right: sourceRoot
            ))
        case .top:
            combinedNode = .split(.init(
                direction: .vertical,
                ratio: 0.5,
                left: sourceRoot,
                right: .leaf(view: target.destinationSurface)
            ))
        case .bottom:
            combinedNode = .split(.init(
                direction: .vertical,
                ratio: 0.5,
                left: .leaf(view: target.destinationSurface),
                right: sourceRoot
            ))
        }

        guard let newTree = try? destController.surfaceTree.replacing(node: destNode, with: combinedNode) else {
            return
        }

        let focusTarget = detachedTree.first ?? target.destinationSurface
        destController.surfaceTree = newTree
        destController.focusedSurface = focusTarget
        target.hostWindow.makeKeyAndOrderFront(nil)
        DispatchQueue.main.async {
            Ghostty.moveFocus(to: focusTarget, from: nil)
        }
        refresh()
    }

    func mergeTabWithCurrent(_ tab: TabItem, zone: TerminalSplitDropZone = .right) {
        guard let currentWindow = window?.tabGroup?.selectedWindow ?? window,
              currentWindow !== tab.window,
              let destController = currentWindow.windowController as? TerminalController,
              let destSurface = destController.focusedSurface ?? destController.surfaceTree.first else {
            return
        }
        let dummyTarget = SplitDropTarget(
            hostWindow: currentWindow,
            destinationSurface: destSurface,
            zone: zone,
            highlightRectInScreen: .zero
        )
        dropTabIntoSplit(tab, target: dummyTarget)
    }

    func openGroupAsGrid(_ group: TabGroupStore.TabGroup) {
        let groupTabs = tabs.filter { $0.groupId == group.id }
        guard groupTabs.count >= 2 else { return }

        let hostTab = groupTabs.first(where: { $0.isSelected }) ?? groupTabs[0]
        guard let hostWindow = hostTab.window,
              let hostController = hostWindow.windowController as? TerminalController else {
            return
        }

        var allSurfaces: [Ghostty.SurfaceView] = []
        for tab in groupTabs {
            guard let w = tab.window,
                  let controller = w.windowController as? TerminalController else {
                continue
            }
            if w === hostWindow {
                allSurfaces.append(contentsOf: controller.surfaceTree)
            } else {
                let detached = controller.detachSurfaceTreeForTransfer()
                allSurfaces.append(contentsOf: detached)
            }
        }

        guard allSurfaces.count >= 2 else { return }
        let gridTree = SplitGridBuilder.build(from: allSurfaces)
        let focusTarget = allSurfaces[0]
        hostController.surfaceTree = gridTree
        hostController.focusedSurface = focusTarget
        hostWindow.makeKeyAndOrderFront(nil)
        DispatchQueue.main.async {
            Ghostty.moveFocus(to: focusTarget, from: nil)
        }
        refresh()
    }

    func unmergeSplitsToTabs(for tab: TabItem) {
        guard let sourceWindow = tab.window,
              let controller = sourceWindow.windowController as? TerminalController,
              controller.surfaceTree.isSplit,
              let appDelegate = NSApplication.shared.delegate as? AppDelegate else {
            return
        }

        let allSurfaces = Array(controller.surfaceTree)
        guard allSurfaces.count > 1 else { return }

        let firstSurface = allSurfaces[0]
        controller.surfaceTree = SplitTree(view: firstSurface)
        controller.focusedSurface = firstSurface

        let groupFrame = sourceWindow.frame
        let sourceColor = (sourceWindow as? TerminalWindow)?.tabColor ?? .none
        var anchor: NSWindow = sourceWindow

        for surface in allSurfaces.dropFirst() {
            let newController = TerminalController(appDelegate.ghostty, withSurfaceTree: SplitTree(view: surface))
            newController.isBackgroundOpaque = controller.isBackgroundOpaque
            guard let newWindow = newController.window else { continue }
            if let terminalWindow = newWindow as? TerminalWindow {
                terminalWindow.tabColor = sourceColor
            }
            if let gid = tab.groupId {
                TabGroupStore.shared.assign(windowID: ObjectIdentifier(newWindow), to: gid)
            }
            if let currentGroup = newWindow.tabGroup, currentGroup !== sourceWindow.tabGroup {
                currentGroup.removeWindow(newWindow)
            }
            newWindow.setFrame(groupFrame, display: false)
            anchor.addTabbedWindowSafely(newWindow, ordered: .above)
            newWindow.setFrame(groupFrame, display: false)
            newController.showWindow(nil)
            anchor = newWindow
        }

        sourceWindow.makeKeyAndOrderFront(nil)
        DispatchQueue.main.async {
            Ghostty.moveFocus(to: firstSurface, from: nil)
        }
        refresh()
    }

    /// A tab group (top-level window) that a tab can be moved into.
    struct WindowTarget: Identifiable {
        let id: ObjectIdentifier
        let title: String
        let window: NSWindow
    }

    /// The tab group `w` belongs to as a move target: keyed by the group
    /// (or the window itself when it isn't in one), named after its
    /// selected tab, with a tab count when it has several.
    private func windowTarget(for w: NSWindow, withCount: Bool) -> WindowTarget {
        let key = w.tabGroup.map { ObjectIdentifier($0) } ?? ObjectIdentifier(w)
        let selected = w.tabGroup?.selectedWindow ?? w
        let count = w.tabGroup?.windows.count ?? 1
        var title = selected.title.isEmpty ? "Window" : selected.title
        if title.hasPrefix("\u{1F514} ") { title = String(title.dropFirst(3)) }
        if withCount, count > 1 { title += " (\(count) tabs)" }
        return WindowTarget(id: key, title: title, window: selected)
    }

    /// Whether `w` is `tab`'s own window or shares its tab group.
    private func isOwnGroup(_ w: NSWindow, for tab: TabItem) -> Bool {
        guard let tabWindow = tab.window else { return false }
        if w === tabWindow { return true }
        if let ownGroup = tabWindow.tabGroup, let group = w.tabGroup { return group === ownGroup }
        return false
    }

    /// Every other terminal window (tab group) the given tab could move
    /// to, one entry per group, in the order macOS lists the windows.
    func otherWindowTargets(for tab: TabItem) -> [WindowTarget] {
        var seen: Set<ObjectIdentifier> = []
        var targets: [WindowTarget] = []
        for controller in TerminalController.all {
            guard let w = controller.window, !isOwnGroup(w, for: tab) else { continue }
            let target = windowTarget(for: w, withCount: true)
            guard seen.insert(target.id).inserted else { continue }
            targets.append(target)
        }
        return targets
    }

    /// Detach the tab into its own top-level window. With `screenPoint`
    /// (e.g. a drop location) the window's top-left lands there; otherwise
    /// it's offset from the window it left so the two are visibly separate.
    func moveTabToNewWindow(_ tab: TabItem, at screenPoint: NSPoint? = nil) {
        guard let w = tab.window else { return }
        guard let tabGroup = w.tabGroup, tabGroup.windows.count > 1 else { return }
        // Detaching a fullscreen tab would drop it into its own fullscreen
        // space, which nobody wants.
        guard !w.styleMask.contains(.fullScreen) else { return }

        let frame = w.frame
        let remaining = tabGroup.windows.filter { $0 !== w }

        // Where the new window goes. A drop point inside the window it's
        // leaving would land it almost exactly on top, so cascade instead.
        var newFrame = frame
        if let screenPoint, !frame.contains(screenPoint) {
            newFrame.origin = NSPoint(
                x: screenPoint.x - 40,
                y: screenPoint.y + 20 - frame.height
            )
        } else {
            newFrame.origin = NSPoint(x: frame.origin.x + 40, y: frame.origin.y - 40)
        }
        if let screen = w.screen ?? NSScreen.main {
            let vf = screen.visibleFrame
            newFrame.origin.x = max(vf.minX, min(newFrame.origin.x, vf.maxX - newFrame.width))
            newFrame.origin.y = max(vf.minY, min(newFrame.origin.y, vf.maxY - newFrame.height))
        }

        tabGroup.removeWindow(w)
        // The windows left behind must not move.
        Self.restoreFrame(frame, for: remaining)
        w.setFrame(newFrame, display: true)
        w.makeKeyAndOrderFront(nil)
        refresh()

        // AppKit finishes tearing down the tab membership a turn later and
        // can re-apply the old group frame to the detached window. Put it
        // back where the user dropped it.
        DispatchQueue.main.async { [weak w] in
            guard let w, w.frame != newFrame else { return }
            w.setFrame(newFrame, display: true)
        }
    }

    /// The frontmost terminal window under `screenPoint` that belongs to a
    /// different tab group than `tab`, or nil when there is none.
    func dropTargetWindow(for tab: TabItem, at screenPoint: NSPoint) -> WindowTarget? {
        for w in NSApp.orderedWindows {
            guard w is TerminalWindow, w.isVisible, w.frame.contains(screenPoint) else { continue }
            // The topmost hit decides: over its own window there's no target.
            if isOwnGroup(w, for: tab) { return nil }
            return windowTarget(for: w, withCount: false)
        }
        return nil
    }

    /// Move the tab to the end of another window's tab group and show it.
    func moveTab(_ tab: TabItem, to target: WindowTarget) {
        guard let w = tab.window else { return }
        guard w !== target.window else { return }
        guard !w.styleMask.contains(.fullScreen),
              !target.window.styleMask.contains(.fullScreen) else { return }

        let anchor = target.window.tabGroup?.windows.last ?? target.window
        // Neither window group should move: the source keeps its frame and
        // the moved tab adopts the target's.
        let sourceFrame = w.frame
        let sourceWindows = (w.tabGroup?.windows ?? []).filter { $0 !== w }
        let targetFrame = anchor.frame

        NSAnimationContext.beginGrouping()
        NSAnimationContext.current.duration = 0
        w.tabGroup?.removeWindow(w)
        Self.restoreFrame(sourceFrame, for: sourceWindows)
        w.setFrame(targetFrame, display: false)
        anchor.addTabbedWindowSafely(w, ordered: .above)
        Self.restoreFrame(targetFrame, for: anchor.tabGroup?.windows ?? [anchor, w])
        w.makeKeyAndOrderFront(nil)
        NSAnimationContext.endGrouping()
        refresh()
    }

    // MARK: - Drag Reordering

    /// Move the dragged tab so it sits before the tab currently at
    /// `insertIndex`, or at the end when `insertIndex == tabs.count`.
    func commitDrag(_ draggedID: ObjectIdentifier, insertAt insertIndex: Int) {
        let index = max(0, min(insertIndex, tabs.count))
        guard let source = tabs.firstIndex(where: { $0.id == draggedID }),
              // The dragged tab's own slot: nothing to do.
              index != source, index != source + 1
        else { return }

        // Snap the list to its final order right away; the window tab
        // group follows a tick later so the UI never waits on the heavy
        // AppKit tab-group work.
        tabs.move(fromOffsets: IndexSet(integer: source), toOffset: index)
        isCommittingDrag = true
        DispatchQueue.main.async { [weak self] in
            self?.reorderWindow(draggedID: draggedID, insertAt: index)
        }
    }

    private func reorderWindow(draggedID: ObjectIdentifier, insertAt insertIndex: Int) {
        isCommittingDrag = false
        defer { refresh() }

        guard let window,
              let tabGroup = window.tabGroup,
              let tabbedWindows = window.tabbedWindows, !tabbedWindows.isEmpty,
              let source = tabbedWindows.firstIndex(where: { ObjectIdentifier($0) == draggedID })
        else { return }

        let index = min(insertIndex, tabbedWindows.count)
        if index == source || index == source + 1 { return }

        let movingWindow = tabbedWindows[source]
        let anchor: NSWindow
        let ordered: NSWindow.OrderingMode
        if index == tabbedWindows.count {
            anchor = tabbedWindows[tabbedWindows.count - 1]
            ordered = .above // after the last tab
        } else {
            anchor = tabbedWindows[index]
            ordered = .below // before the anchor tab
        }
        let selectedWindow = tabGroup.selectedWindow
        // While detached, AppKit may reposition the window (it's briefly a
        // standalone window), and the group can then adopt that frame when
        // it rejoins. Pin the frame across the mutation.
        let groupFrame = window.frame

        // The window must leave the group before re-adding at the anchor;
        // adding a window already in the group appends it at the end.
        NSAnimationContext.beginGrouping()
        NSAnimationContext.current.duration = 0
        tabGroup.removeWindow(movingWindow)
        movingWindow.setFrame(groupFrame, display: false)
        anchor.addTabbedWindowSafely(movingWindow, ordered: ordered)
        Self.restoreFrame(groupFrame, for: anchor.tabGroup?.windows ?? [anchor, movingWindow])
        selectedWindow?.makeKeyAndOrderFront(nil)
        NSAnimationContext.endGrouping()
    }

    /// Put every window of a tab group back at `frame` if the group
    /// mutation moved any of them.
    private static func restoreFrame(_ frame: NSRect, for windows: [NSWindow]) {
        for w in windows where w.frame != frame {
            w.setFrame(frame, display: false)
        }
    }

    func closeTabsToTheRight(of tab: TabItem) {
        guard let window else { return }
        let tabWindows: [NSWindow]
        if let tabbedWindows = window.tabbedWindows, !tabbedWindows.isEmpty {
            tabWindows = tabbedWindows
        } else {
            return
        }
        guard let idx = tabWindows.firstIndex(where: { ObjectIdentifier($0) == tab.id }) else { return }
        for w in tabWindows[(idx + 1)...] {
            if let controller = w.windowController as? TerminalController {
                controller.closeTab(nil)
            }
        }
    }
}
