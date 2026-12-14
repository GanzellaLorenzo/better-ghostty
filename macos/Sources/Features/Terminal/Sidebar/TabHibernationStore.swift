import Cocoa
import Combine

/// Stores hibernated tabs per window tab group and coordinates tab hibernation/wake
/// so idle terminal tabs can free their PTYs/processes (0% CPU and RAM) and restore
/// cleanly on demand.
@MainActor
final class TabHibernationStore: ObservableObject {
    static let shared = TabHibernationStore()
    static let autoHibernateMinutesKey = "BetterGhosttyAutoHibernateMinutes"
    static let resumeCommandsUserInfoKey = CodingUserInfoKey(rawValue: "betterGhostty.resumeCommands")!

    struct HibernatedTab: Identifiable, Equatable {
        let id: UUID
        let title: String
        let titleOverride: String?
        let pwd: String?
        let gitBranch: String?
        let tabColor: TerminalTabColor
        let paneCount: Int
        let focusedSurfaceId: UUID?
        let splitTreeData: Data
        let originalIndex: Int
        let hibernatedAt: Date
        let resumeCommands: [UUID: String]
        let resumeSummary: String?
        var groupId: UUID?

        init(
            id: UUID,
            title: String,
            titleOverride: String?,
            pwd: String?,
            gitBranch: String?,
            tabColor: TerminalTabColor,
            paneCount: Int,
            focusedSurfaceId: UUID?,
            splitTreeData: Data,
            originalIndex: Int,
            hibernatedAt: Date,
            resumeCommands: [UUID: String] = [:],
            resumeSummary: String? = nil,
            groupId: UUID? = nil
        ) {
            self.id = id
            self.title = title
            self.titleOverride = titleOverride
            self.pwd = pwd
            self.gitBranch = gitBranch
            self.tabColor = tabColor
            self.paneCount = paneCount
            self.focusedSurfaceId = focusedSurfaceId
            self.splitTreeData = splitTreeData
            self.originalIndex = originalIndex
            self.hibernatedAt = hibernatedAt
            self.resumeCommands = resumeCommands
            self.resumeSummary = resumeSummary
            self.groupId = groupId
        }

        /// The last path component of the pwd, for compact display.
        var directoryName: String? {
            guard let pwd, !pwd.isEmpty else { return nil }
            return (pwd as NSString).lastPathComponent
        }

        /// Title with bell emoji stripped, matching `SidebarTabManager.TabItem.displayTitle`.
        var displayTitle: String {
            let bellPrefix = "\u{1F514} "
            let cleaned = title.hasPrefix(bellPrefix) ? String(title.dropFirst(bellPrefix.count)) : title
            return cleaned.isEmpty ? "Terminal" : cleaned
        }
    }

    private final class GroupBucket {
        weak var tabGroup: NSWindowTabGroup?
        weak var fallbackWindow: NSWindow?
        var tabs: [HibernatedTab]

        init(tabGroup: NSWindowTabGroup?, fallbackWindow: NSWindow?, tabs: [HibernatedTab] = []) {
            self.tabGroup = tabGroup
            self.fallbackWindow = fallbackWindow
            self.tabs = tabs
        }

        var isOrphaned: Bool {
            if let tabGroup {
                return tabGroup.windows.isEmpty
            }
            return fallbackWindow == nil
        }
    }

    private var buckets: [ObjectIdentifier: GroupBucket] = [:]
    private var pinnedWindowIDs: Set<ObjectIdentifier> = []
    private var hibernatingWindowIDs: Set<ObjectIdentifier> = []
    private var lastActiveAt: [ObjectIdentifier: Date] = [:]

    @Published private(set) var version: UInt64 = 0

    private var observers: [NSObjectProtocol] = []
    private var idleTimer: Timer?

    init(observeNotifications: Bool = true) {
        guard observeNotifications else { return }

        let center = NotificationCenter.default

        let becomeKey = center.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                guard let self, let w = notification.object as? TerminalWindow else { return }
                self.markActive(windowID: ObjectIdentifier(w))
            }
        }
        observers.append(becomeKey)

        let resignKey = center.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                guard let self, let w = notification.object as? TerminalWindow else { return }
                self.markActive(windowID: ObjectIdentifier(w))
            }
        }
        observers.append(resignKey)

        let willClose = center.addObserver(
            forName: NSWindow.willCloseNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                guard let self, let w = notification.object as? NSWindow else { return }
                let wid = ObjectIdentifier(w)
                self.clearWindowState(wid)
                // Wait a runloop tick so AppKit removes the closing window from its tabGroup first.
                DispatchQueue.main.async { [weak self] in
                    self?.pruneEmptyBuckets()
                }
            }
        }
        observers.append(willClose)

        idleTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.autoHibernateMinutes > 0 else { return }
                self.runAutoHibernatePass()
            }
        }
    }

    deinit {
        idleTimer?.invalidate()
        observers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    // MARK: - Bucket Management

    static func groupKey(for window: NSWindow) -> ObjectIdentifier {
        window.tabGroup.map(ObjectIdentifier.init) ?? ObjectIdentifier(window)
    }

    func hibernatedTabs(for key: ObjectIdentifier) -> [HibernatedTab] {
        buckets[key]?.tabs ?? []
    }

    func hibernatedTabs(for window: NSWindow) -> [HibernatedTab] {
        hibernatedTabs(for: Self.groupKey(for: window))
    }

    func add(_ tab: HibernatedTab, to tabGroup: NSWindowTabGroup?, fallbackWindow: NSWindow) {
        let key = tabGroup.map(ObjectIdentifier.init) ?? ObjectIdentifier(fallbackWindow)
        if let bucket = buckets[key] {
            bucket.tabGroup = tabGroup
            bucket.fallbackWindow = tabGroup == nil ? fallbackWindow : nil
            bucket.tabs.append(tab)
        } else {
            buckets[key] = GroupBucket(
                tabGroup: tabGroup,
                fallbackWindow: tabGroup == nil ? fallbackWindow : nil,
                tabs: [tab]
            )
        }
        version &+= 1
    }

    func addForTesting(_ tab: HibernatedTab, key: ObjectIdentifier) {
        if let bucket = buckets[key] {
            bucket.tabs.append(tab)
        } else {
            buckets[key] = GroupBucket(tabGroup: nil, fallbackWindow: nil, tabs: [tab])
        }
        version &+= 1
    }

    @discardableResult
    func remove(id: UUID, from key: ObjectIdentifier) -> HibernatedTab? {
        guard let bucket = buckets[key],
              let idx = bucket.tabs.firstIndex(where: { $0.id == id }) else { return nil }
        let removed = bucket.tabs.remove(at: idx)
        if bucket.tabs.isEmpty {
            buckets.removeValue(forKey: key)
        }
        version &+= 1
        return removed
    }

    func removeAll(for key: ObjectIdentifier) {
        guard buckets.removeValue(forKey: key) != nil else { return }
        version &+= 1
    }

    func clearGroup(groupId: UUID, in key: ObjectIdentifier) {
        guard let bucket = buckets[key] else { return }
        var changed = false
        for i in bucket.tabs.indices where bucket.tabs[i].groupId == groupId {
            bucket.tabs[i].groupId = nil
            changed = true
        }
        if changed {
            version &+= 1
        }
    }

    func pruneEmptyBuckets() {
        let keysToRemove = buckets.compactMap { key, bucket -> ObjectIdentifier? in
            (bucket.isOrphaned || bucket.tabs.isEmpty) ? key : nil
        }
        guard !keysToRemove.isEmpty else { return }
        for key in keysToRemove {
            buckets.removeValue(forKey: key)
        }
        version &+= 1
    }

    // MARK: - Pinning & Idle Tracking

    func isPinned(_ windowID: ObjectIdentifier) -> Bool {
        pinnedWindowIDs.contains(windowID)
    }

    func togglePin(_ windowID: ObjectIdentifier) {
        if pinnedWindowIDs.contains(windowID) {
            pinnedWindowIDs.remove(windowID)
        } else {
            pinnedWindowIDs.insert(windowID)
        }
        version &+= 1
    }

    func clearWindowState(_ windowID: ObjectIdentifier) {
        pinnedWindowIDs.remove(windowID)
        hibernatingWindowIDs.remove(windowID)
        lastActiveAt.removeValue(forKey: windowID)
    }

    func isHibernating(_ windowID: ObjectIdentifier) -> Bool {
        hibernatingWindowIDs.contains(windowID)
    }

    var autoHibernateMinutes: Int {
        get {
            max(0, UserDefaults.standard.integer(forKey: Self.autoHibernateMinutesKey))
        }
        set {
            UserDefaults.standard.set(max(0, newValue), forKey: Self.autoHibernateMinutesKey)
            version &+= 1
        }
    }

    func markActive(windowID: ObjectIdentifier, at date: Date = Date()) {
        lastActiveAt[windowID] = date
    }

    func isEligibleForAutoHibernate(
        windowID: ObjectIdentifier,
        isSelected: Bool,
        hasRunningProcess: Bool,
        now: Date = Date(),
        thresholdMinutes: Int
    ) -> Bool {
        guard thresholdMinutes > 0,
              !isSelected,
              !hasRunningProcess,
              !pinnedWindowIDs.contains(windowID) else {
            return false
        }

        guard let lastActive = lastActiveAt[windowID] else {
            // Seed first observation so newly discovered tabs get a full idle window.
            lastActiveAt[windowID] = now
            return false
        }

        return now.timeIntervalSince(lastActive) >= Double(thresholdMinutes * 60)
    }

    func runAutoHibernatePass(now: Date = Date()) {
        let threshold = autoHibernateMinutes
        guard threshold > 0 else { return }

        var groupsByID: [ObjectIdentifier: NSWindowTabGroup] = [:]
        for controller in TerminalController.all {
            guard let tabGroup = controller.window?.tabGroup else { continue }
            groupsByID[ObjectIdentifier(tabGroup)] = tabGroup
        }

        for tabGroup in groupsByID.values {
            let windows = tabGroup.windows.filter { !isHibernating(ObjectIdentifier($0)) }
            guard windows.count > 1 else { continue }

            let selected = tabGroup.selectedWindow
            var remainingLive = windows.count

            for w in windows {
                guard remainingLive > 1 else { break }
                let wid = ObjectIdentifier(w)
                if w === selected {
                    markActive(windowID: wid, at: now)
                    continue
                }

                guard let controller = w.windowController as? TerminalController else { continue }
                let hasRunningProcess = controller.surfaceTree.contains(where: { $0.needsConfirmQuit })

                if isEligibleForAutoHibernate(
                    windowID: wid,
                    isSelected: false,
                    hasRunningProcess: hasRunningProcess,
                    now: now,
                    thresholdMinutes: threshold
                ) {
                    if Self.hibernateWindow(w) {
                        remainingLive -= 1
                    }
                }
            }
        }
    }

    // MARK: - Hibernate & Wake Operations

    @discardableResult
    static func hibernateWindow(_ targetWindow: NSWindow) -> Bool {
        let wid = ObjectIdentifier(targetWindow)
        guard !shared.isHibernating(wid),
              let controller = targetWindow.windowController as? TerminalController,
              let tabGroup = targetWindow.tabGroup else {
            return false
        }

        let liveWindows = tabGroup.windows.filter { !shared.isHibernating(ObjectIdentifier($0)) }
        guard liveWindows.count > 1,
              let originalIndex = liveWindows.firstIndex(of: targetWindow) else {
            return false
        }

        if tabGroup.selectedWindow === targetWindow {
            let neighbor = originalIndex > 0 ? liveWindows[originalIndex - 1] : liveWindows[originalIndex + 1]
            neighbor.makeKeyAndOrderFront(nil)
        }

        var resumeCommands: [UUID: String] = [:]
        var sessionLabels: [String] = []
        var pidsToExit: [pid_t] = []

        for surface in controller.surfaceTree {
            if let detected = TabSessionDetector.detectSession(for: surface) {
                resumeCommands[surface.id] = detected.resumeCommand
                sessionLabels.append(detected.label)
                if let pid = detected.pid, pid > 0 {
                    pidsToExit.append(pid)
                }
            }
        }

        let resumeSummary: String?
        if sessionLabels.count == 1 {
            resumeSummary = sessionLabels[0]
        } else if sessionLabels.count > 1 {
            resumeSummary = "\(sessionLabels.count) sessions"
        } else {
            resumeSummary = nil
        }

        let splitTreeData = (try? JSONEncoder().encode(controller.surfaceTree)) ?? Data()
        let paneCount = max(1, controller.surfaceTree.reduce(0) { count, _ in count + 1 })
        let pwd = controller.focusedSurface?.pwd
        let hibernated = HibernatedTab(
            id: UUID(),
            title: targetWindow.title,
            titleOverride: controller.titleOverride,
            pwd: pwd,
            gitBranch: pwd.flatMap { SidebarTabManager.gitBranch(at: $0) },
            tabColor: (targetWindow as? TerminalWindow)?.tabColor ?? .none,
            paneCount: paneCount,
            focusedSurfaceId: controller.focusedSurface?.id,
            splitTreeData: splitTreeData,
            originalIndex: originalIndex,
            hibernatedAt: Date(),
            resumeCommands: resumeCommands,
            resumeSummary: resumeSummary,
            groupId: TabGroupStore.shared.groupId(forWindow: wid)
        )

        shared.add(hibernated, to: tabGroup, fallbackWindow: targetWindow)

        if pidsToExit.isEmpty {
            shared.clearWindowState(wid)
            controller.closeForHibernation()
            return true
        }

        // Graceful shutdown: send SIGTERM so CLI tools (e.g. Claude Code SessionEnd hooks)
        // finish cleanly before the PTY is torn down, while already showing the tab as
        // sleeping in the sidebar.
        shared.hibernatingWindowIDs.insert(wid)
        shared.version &+= 1
        for pid in pidsToExit {
            kill(pid, SIGTERM)
        }

        Task { @MainActor [weak controller, weak targetWindow] in
            for _ in 0..<35 {
                let allExited = pidsToExit.allSatisfy { kill($0, 0) != 0 }
                if allExited { break }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            shared.clearWindowState(wid)
            if let controller, targetWindow != nil {
                controller.closeForHibernation()
            }
            shared.version &+= 1
        }
        return true
    }

    @discardableResult
    static func wakeTab(_ hibernated: HibernatedTab, in hostWindow: NSWindow) -> Bool {
        guard let appDelegate = NSApplication.shared.delegate as? AppDelegate,
              let ghosttyApp = appDelegate.ghostty.app else {
            return false
        }

        let tree: SplitTree<Ghostty.SurfaceView>
        let decoder = JSONDecoder()
        decoder.userInfo[resumeCommandsUserInfoKey] = hibernated.resumeCommands
        if !hibernated.splitTreeData.isEmpty,
           let decoded = try? decoder.decode(SplitTree<Ghostty.SurfaceView>.self, from: hibernated.splitTreeData),
           !decoded.isEmpty {
            tree = decoded
        } else {
            let fallbackUUID = UUID()
            var config = Ghostty.SurfaceConfiguration()
            config.workingDirectory = hibernated.pwd
            config.environmentVariables["GHOSTTY_SOCKET"] = "/tmp/ghostty-\(getuid()).sock"
            config.environmentVariables["GHOSTTY_TAB_ID"] = fallbackUUID.uuidString
            if let cmd = hibernated.resumeCommands.values.first,
               !Ghostty.Shell.containsControlCharacters(cmd) {
                config.initialInput = "\(cmd)\n"
            }
            tree = SplitTree(view: Ghostty.SurfaceView(ghosttyApp, baseConfig: config, uuid: fallbackUUID))
        }

        let controller = TerminalController(appDelegate.ghostty, withSurfaceTree: tree)
        if let hostController = hostWindow.windowController as? TerminalController {
            controller.isBackgroundOpaque = hostController.isBackgroundOpaque
        }
        controller.titleOverride = hibernated.titleOverride

        guard let newWindow = controller.window else { return false }
        if let terminalWindow = newWindow as? TerminalWindow {
            terminalWindow.tabColor = hibernated.tabColor
        }
        if let gid = hibernated.groupId {
            TabGroupStore.shared.assign(windowID: ObjectIdentifier(newWindow), to: gid)
        }

        let groupFrame = hostWindow.frame
        if let currentGroup = newWindow.tabGroup, currentGroup !== hostWindow.tabGroup {
            currentGroup.removeWindow(newWindow)
        }

        let existing = hostWindow.tabGroup?.windows ?? [hostWindow]
        if hibernated.originalIndex < existing.count {
            existing[hibernated.originalIndex].addTabbedWindowSafely(newWindow, ordered: .below)
        } else {
            (existing.last ?? hostWindow).addTabbedWindowSafely(newWindow, ordered: .above)
        }
        newWindow.setFrame(groupFrame, display: false)
        hostWindow.tabGroup?.selectedWindow = newWindow

        controller.showWindow(nil)
        newWindow.makeKeyAndOrderFront(nil)

        let targetSurfaceID = hibernated.focusedSurfaceId
        DispatchQueue.main.async {
            if let targetSurfaceID,
               let target = controller.surfaceTree.first(where: { $0.id == targetSurfaceID }) {
                Ghostty.moveFocus(to: target, from: nil)
            } else if let first = controller.surfaceTree.first {
                Ghostty.moveFocus(to: first, from: nil)
            }
        }

        shared.remove(id: hibernated.id, from: groupKey(for: hostWindow))
        return true
    }
}
