import SwiftUI

// MARK: - SidebarTheme

struct SidebarTheme: Equatable {
    let background: Color
    let foreground: Color
    let secondaryText: Color
    let activeTabBackground: Color
    let attentionColor: Color

    /// Create from Ghostty terminal colors.
    static func from(background: NSColor, foreground: NSColor) -> SidebarTheme {
        let bgLuminance = background.luminance
        let sidebarBg: Color
        if bgLuminance > 0.5 {
            // Light theme: darken sidebar slightly
            sidebarBg = Color(nsColor: background.darken(by: 0.05))
        } else {
            // Dark theme: lighten sidebar slightly
            sidebarBg = Color(nsColor: background.blended(withFraction: 0.08, of: NSColor.white) ?? background)
        }

        let fg = Color(nsColor: foreground)

        return SidebarTheme(
            background: sidebarBg,
            foreground: fg,
            secondaryText: fg.opacity(0.6),
            activeTabBackground: fg.opacity(0.12),
            attentionColor: .orange
        )
    }

    /// Sensible default when no terminal colors are available yet.
    static var `default`: SidebarTheme {
        SidebarTheme(
            background: Color(nsColor: .controlBackgroundColor),
            foreground: .primary,
            secondaryText: .secondary,
            activeTabBackground: Color.accentColor.opacity(0.12),
            attentionColor: .orange
        )
    }
}

// MARK: - SidebarField

enum SidebarField: String, Hashable {
    case title
    case directory
    case gitBranch = "git-branch"
    case status

    static let defaultFields: Set<SidebarField> = [.title, .directory, .gitBranch, .status]
}

// MARK: - SidebarView

/// A vertical sidebar that displays the list of tabs for the current window group.
struct SidebarView: View {
    @ObservedObject var tabManager: SidebarTabManager
    var theme: SidebarTheme
    var fields: Set<SidebarField> = SidebarField.defaultFields
    /// Git panel model; nil when the panel is disabled via `sidebar-git`.
    var gitModel: GitPanelModel?

    @AppStorage("SidebarShowCardBorder") private var showCardBorder: Bool = true
    @AppStorage("SidebarDimInactiveColors") private var dimInactiveColors: Bool = false
    @AppStorage(TabHibernationStore.autoHibernateMinutesKey) private var autoHibernateMinutes: Int = 0

    @State private var showSleepingSection: Bool = true

    /// Card frames keyed by tab ID, in the list coordinate space; a drag
    /// snapshots these as its stable geometry reference.
    @State private var rowFrames: [ObjectIdentifier: CGRect] = [:]
    /// The in-flight drag, or nil. All reorder math runs against the
    /// snapshot taken at drag start, so live layout can't feed back.
    @State private var dragState: TabDragState?

    private static let dropSpaceName = "SidebarTabDrop"
    /// Must match the tab list's VStack spacing.
    private static let rowSpacing: CGFloat = 4
    private static let autoHibernateOptions: [Int] = [0, 5, 15, 30, 60]

    var body: some View {
        VStack(spacing: 0) {
            sidebarToolbar

            Divider()
                .opacity(0.25)

            tabList

            if let gitModel {
                GitPanelView(model: gitModel, theme: theme)
                    .onReceive(tabManager.$tabs) { tabs in
                        gitModel.pwd = tabs.first(where: { $0.isSelected })?.pwd
                    }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.background)
    }

    private var sidebarToolbar: some View {
        HStack(spacing: 6) {
            Text(toolbarSummary)
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(theme.secondaryText)
                .lineLimit(1)

            Spacer(minLength: 4)

            Button {
                tabManager.newTab()
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(theme.secondaryText)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("New Tab")

            Button {
                let activeTab = tabManager.tabs.first(where: { $0.isSelected })
                tabManager.promptCreateGroup(for: activeTab)
            } label: {
                Image(systemName: "folder.badge.plus")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(theme.secondaryText)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("New Tab Group")

            Button {
                if let target = tabManager.tabs.first(where: { $0.isSelected }) ?? tabManager.tabs.first {
                    tabManager.hibernateOtherTabs(target)
                }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "moon.zzz")
                        .font(.system(size: 10))
                    Text("Sleep")
                        .font(.system(size: 10, weight: .medium))
                }
                .foregroundColor(tabManager.tabs.count > 1 ? theme.foreground : theme.secondaryText)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(theme.secondaryText.opacity(tabManager.tabs.count > 1 ? 0.16 : 0.07))
                .clipShape(RoundedRectangle(cornerRadius: 5))
            }
            .buttonStyle(.plain)
            .disabled(tabManager.tabs.count <= 1)
            .opacity(tabManager.tabs.count > 1 ? 1.0 : 0.45)
            .help(tabManager.tabs.count > 1 ? "Hibernate all other tabs (0% CPU/RAM)" : "Open another tab to hibernate idle tabs")

            Menu {
                autoHibernateMenuItems
            } label: {
                HStack(spacing: 2) {
                    Image(systemName: "timer")
                        .font(.system(size: 11))
                    if autoHibernateMinutes > 0 {
                        Text("\(autoHibernateMinutes)m")
                            .font(.system(size: 9, weight: .semibold))
                    }
                }
                .foregroundColor(autoHibernateMinutes > 0 ? theme.attentionColor : theme.secondaryText)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help(autoHibernateMinutes > 0 ? "Auto-hibernate after \(autoHibernateMinutes)m idle" : "Auto-hibernate idle tabs: Off")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private var toolbarSummary: String {
        let activeText = "\(tabManager.tabs.count) active"
        if tabManager.hibernatedTabs.isEmpty {
            return activeText
        }
        return "\(activeText) · \(tabManager.hibernatedTabs.count) sleeping"
    }

    @ViewBuilder
    private var autoHibernateMenuItems: some View {
        ForEach(Self.autoHibernateOptions, id: \.self) { minutes in
            Button {
                autoHibernateMinutes = minutes
            } label: {
                let label = minutes == 0 ? "Off" : "\(minutes) minutes"
                if autoHibernateMinutes == minutes {
                    Label(label, systemImage: "checkmark")
                } else {
                    Text(label)
                }
            }
        }
    }

    private var groupedIDs: Set<UUID> {
        Set(tabManager.tabGroups.map(\.id))
    }

    private var ungroupedLiveTabs: [SidebarTabManager.TabItem] {
        let validGroups = groupedIDs
        return tabManager.tabs.filter { tab in
            guard let gid = tab.groupId else { return true }
            return !validGroups.contains(gid)
        }
    }

    private var ungroupedHibernatedTabs: [TabHibernationStore.HibernatedTab] {
        let validGroups = groupedIDs
        return tabManager.hibernatedTabs.filter { tab in
            guard let gid = tab.groupId else { return true }
            return !validGroups.contains(gid)
        }
    }

    private var tabList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Self.rowSpacing) {
                ForEach(tabManager.tabGroups) { group in
                    groupSection(group)
                }

                ForEach(ungroupedLiveTabs) { tab in
                    tabCardRow(for: tab)
                }

                if !ungroupedHibernatedTabs.isEmpty {
                    sleepingSection
                }
            }
            .padding(.horizontal, 8)
            .padding(.top, 8)
            .padding(.bottom, 8)
        }
        .coordinateSpace(name: Self.dropSpaceName)
        .onPreferenceChange(SidebarRowFrameKey.self) { rowFrames = $0 }
    }

    @ViewBuilder
    private func groupSection(_ group: TabGroupStore.TabGroup) -> some View {
        let liveTabs = tabManager.tabs.filter { $0.groupId == group.id }
        let sleepingTabs = tabManager.hibernatedTabs.filter { $0.groupId == group.id }
        let groupDotColor = group.color.displayColor.map { Color(nsColor: $0) } ?? theme.secondaryText

        VStack(alignment: .leading, spacing: Self.rowSpacing) {
            HStack(spacing: 5) {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        tabManager.toggleGroupCollapse(group)
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: group.isCollapsed ? "chevron.right" : "chevron.down")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundColor(theme.secondaryText)

                        Circle()
                            .fill(groupDotColor)
                            .frame(width: 7, height: 7)

                        Text(group.name)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(theme.foreground)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        Text(sleepingTabs.isEmpty ? "\(liveTabs.count)" : "\(liveTabs.count)·\(sleepingTabs.count)💤")
                            .font(.system(size: 9, weight: .medium))
                            .foregroundColor(theme.secondaryText)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(theme.secondaryText.opacity(0.14))
                            .clipShape(Capsule())
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Spacer(minLength: 4)

                if liveTabs.count >= 2 {
                    Button {
                        tabManager.openGroupAsGrid(group)
                    } label: {
                        Image(systemName: "rectangle.split.2x2")
                            .font(.system(size: 10))
                            .foregroundColor(theme.secondaryText)
                            .frame(width: 18, height: 18)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Open group in split grid")
                }

                if !liveTabs.isEmpty && tabManager.tabs.count > 1 {
                    Button {
                        tabManager.hibernateGroup(group)
                    } label: {
                        Image(systemName: "moon.zzz")
                            .font(.system(size: 10))
                            .foregroundColor(theme.secondaryText)
                            .frame(width: 18, height: 18)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Hibernate group tabs (0% CPU/RAM)")
                }

                if !sleepingTabs.isEmpty {
                    Button {
                        tabManager.wakeGroup(group)
                    } label: {
                        Image(systemName: "bolt.circle")
                            .font(.system(size: 10))
                            .foregroundColor(theme.attentionColor)
                            .frame(width: 18, height: 18)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Wake sleeping tabs in group")
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(groupDotColor.opacity(0.10))
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .contextMenu {
                Button("Rename Group...") {
                    tabManager.promptRenameGroup(group)
                }

                Menu("Group Color") {
                    ForEach(TerminalTabColor.allCases.filter { $0 != .none }, id: \.self) { color in
                        Button {
                            tabManager.setGroupColor(color, for: group)
                        } label: {
                            Label {
                                Text(color.localizedName)
                            } icon: {
                                Image(nsImage: color.swatchImage(selected: color == group.color))
                            }
                        }
                    }
                }

                Divider()

                Button("Open Group as Split Grid") {
                    tabManager.openGroupAsGrid(group)
                }
                .disabled(liveTabs.count < 2)

                Button("Hibernate Group Tabs") {
                    tabManager.hibernateGroup(group)
                }
                .disabled(liveTabs.isEmpty || tabManager.tabs.count <= 1)

                Button("Wake Group Tabs") {
                    tabManager.wakeGroup(group)
                }
                .disabled(sleepingTabs.isEmpty)

                Divider()

                Button("Ungroup All") {
                    tabManager.ungroupAll(in: group)
                }
            }

            if !group.isCollapsed {
                VStack(alignment: .leading, spacing: Self.rowSpacing) {
                    ForEach(liveTabs) { tab in
                        tabCardRow(for: tab)
                    }
                    ForEach(sleepingTabs) { hibernated in
                        hibernatedCardRow(for: hibernated)
                    }
                }
                .padding(.leading, 8)
            }
        }
        .padding(.bottom, 4)
    }

    @ViewBuilder
    private func tabCardRow(for tab: SidebarTabManager.TabItem) -> some View {
        SidebarTabCard(
            tab: tab,
            theme: theme,
            fields: fields,
            showCardBorder: showCardBorder,
            dimInactive: dimInactiveColors,
            canHibernate: tabManager.tabs.count > 1,
            onSelect: { tabManager.selectTab(tab) },
            onHibernate: { tabManager.hibernateTab(tab) }
        )
        .background(rowFrameReporter(tab.id))
        .offset(y: offsetY(for: tab.id))
        .opacity(isDetached(tab.id) ? 0.35 : 1.0)
        .scaleEffect(isLifted(tab.id) ? 1.02 : 1.0)
        .shadow(
            color: .black.opacity(isLifted(tab.id) ? 0.25 : 0),
            radius: 6, y: 2
        )
        .zIndex(dragState?.id == tab.id ? 1 : 0)
        .gesture(dragGesture(for: tab))
        .contextMenu {
            Button("Rename Tab...") {
                tabManager.promptRenameTab(tab)
            }

            Button(tab.isPinned ? "Unpin Tab" : "Pin Tab (Prevent Auto-Hibernate)") {
                tabManager.togglePin(tab)
            }

            Menu("Group") {
                Button("New Group...") {
                    tabManager.promptCreateGroup(for: tab)
                }

                if !tabManager.tabGroups.isEmpty {
                    Divider()
                    ForEach(tabManager.tabGroups) { group in
                        Button {
                            tabManager.assignTab(tab, toGroup: group.id)
                        } label: {
                            if tab.groupId == group.id {
                                Label(group.name, systemImage: "checkmark")
                            } else {
                                Text(group.name)
                            }
                        }
                    }
                }

                if tab.groupId != nil {
                    Divider()
                    Button("Remove from Group") {
                        tabManager.ungroupTab(tab)
                    }
                }
            }

            Divider()

            Button("Hibernate Tab (0% Idle)") {
                tabManager.hibernateTab(tab)
            }
            .disabled(tabManager.tabs.count <= 1)

            Button("Hibernate Other Tabs") {
                tabManager.hibernateOtherTabs(tab)
            }
            .disabled(tabManager.tabs.count <= 1)

            Menu("Auto-Hibernate Idle Tabs") {
                autoHibernateMenuItems
            }

            Divider()

            Menu("Tab Color") {
                ForEach(TerminalTabColor.allCases, id: \.self) { color in
                    Button {
                        tabManager.setTabColor(color, for: tab)
                    } label: {
                        Label {
                            Text(color.localizedName)
                        } icon: {
                            Image(nsImage: color.swatchImage(selected: color == tab.tabColor))
                        }
                    }
                }
            }

            Toggle("Show Tab Border", isOn: $showCardBorder)
            Toggle("Dim Inactive Tab Colors", isOn: $dimInactiveColors)

            Divider()

            Button("Move to New Window") {
                tabManager.moveTabToNewWindow(tab)
            }
            .disabled(tabManager.tabs.count <= 1)

            if !tab.isSelected {
                Button("Split with Current Tab") {
                    tabManager.mergeTabWithCurrent(tab)
                }
            }

            if tab.paneCount > 1 {
                Button("Unmerge Splits to Tabs") {
                    tabManager.unmergeSplitsToTabs(for: tab)
                }
            }

            let windowTargets = tabManager.otherWindowTargets(for: tab)
            if !windowTargets.isEmpty {
                Menu("Move to Window") {
                    ForEach(windowTargets) { target in
                        Button(target.title) {
                            tabManager.moveTab(tab, to: target)
                        }
                    }
                }
            }

            Divider()

            Button("Close Tab") {
                tabManager.closeTab(tab)
            }

            Button("Close Other Tabs") {
                tabManager.closeOtherTabs(tab)
            }
            .disabled(tabManager.tabs.count <= 1)

            Button("Close Tabs to the Right") {
                tabManager.closeTabsToTheRight(of: tab)
            }
            .disabled({
                guard let idx = tabManager.tabs.firstIndex(where: { $0.id == tab.id }) else { return true }
                return idx >= tabManager.tabs.count - 1
            }())
        }
    }

    @ViewBuilder
    private func hibernatedCardRow(for hibernated: TabHibernationStore.HibernatedTab) -> some View {
        SidebarHibernatedCard(
            tab: hibernated,
            theme: theme,
            fields: fields,
            showCardBorder: showCardBorder,
            onWake: { tabManager.wakeHibernatedTab(hibernated) },
            onDiscard: { tabManager.discardHibernatedTab(hibernated) }
        )
        .contextMenu {
            Button("Wake Tab") {
                tabManager.wakeHibernatedTab(hibernated)
            }
            Button("Discard Hibernated Tab") {
                tabManager.discardHibernatedTab(hibernated)
            }
            Divider()
            Button("Wake All") {
                tabManager.wakeAllHibernatedTabs()
            }
            Button("Discard All") {
                tabManager.discardAllHibernatedTabs()
            }
        }
    }

    private var sleepingSection: some View {
        VStack(alignment: .leading, spacing: Self.rowSpacing) {
            HStack(spacing: 4) {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        showSleepingSection.toggle()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: showSleepingSection ? "chevron.down" : "chevron.right")
                            .font(.system(size: 8, weight: .semibold))
                        Text("SLEEPING (\(ungroupedHibernatedTabs.count))")
                            .font(.system(size: 10, weight: .semibold))
                        Text("0%")
                            .font(.system(size: 9, weight: .medium))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(theme.secondaryText.opacity(0.15))
                            .clipShape(Capsule())
                    }
                    .foregroundColor(theme.secondaryText)
                }
                .buttonStyle(.plain)

                Spacer()

                Menu {
                    Button("Wake All Tabs") {
                        tabManager.wakeAllHibernatedTabs()
                    }
                    Button("Discard All Sleeping Tabs") {
                        tabManager.discardAllHibernatedTabs()
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 10))
                        .foregroundColor(theme.secondaryText)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
            .padding(.horizontal, 4)
            .padding(.top, 10)

            if showSleepingSection {
                ForEach(ungroupedHibernatedTabs) { hibernated in
                    hibernatedCardRow(for: hibernated)
                }
            }
        }
    }

    private func rowFrameReporter(_ id: ObjectIdentifier) -> some View {
        GeometryReader { geo in
            Color.clear.preference(
                key: SidebarRowFrameKey.self,
                value: [id: geo.frame(in: .named(Self.dropSpaceName))]
            )
        }
    }

    // MARK: Drag to reorder

    /// Whether the card shows the lift (scale + shadow): while actively
    /// dragged, but not during the settle glide — the lift animates down
    /// together with the card sliding into its slot.
    private func isLifted(_ tabID: ObjectIdentifier) -> Bool {
        guard let drag = dragState else { return false }
        return drag.id == tabID && !drag.settling && !drag.detached
    }

    private func isDetached(_ tabID: ObjectIdentifier) -> Bool {
        guard let drag = dragState else { return false }
        return drag.id == tabID && drag.detached
    }

    /// The dragged card follows the cursor; every other card shifts by one
    /// dragged-card height toward the vacated slot when the drag's target
    /// position passes it.
    private func offsetY(for tabID: ObjectIdentifier) -> CGFloat {
        guard let drag = dragState else { return 0 }
        // While detached the card rests dimmed in its home slot; the
        // floating ghost is what follows the cursor.
        if drag.detached { return 0 }
        if drag.id == tabID { return drag.offsetY }
        guard let myIndex = drag.order.firstIndex(of: tabID) else { return 0 }

        let source = drag.sourceIndex
        // This card's position among the non-dragged cards, and where that
        // position ends up once the dragged card occupies the target slot.
        let j = myIndex < source ? myIndex : myIndex - 1
        let finalPos = j < drag.targetSlot ? j : j + 1
        return CGFloat(finalPos - myIndex) * (drag.draggedHeight + Self.rowSpacing)
    }

    private func dragGesture(for tab: SidebarTabManager.TabItem) -> some Gesture {
        DragGesture(minimumDistance: 5)
            .onChanged { value in
                if let drag = dragState, drag.id != tab.id || drag.settling { return }
                if dragState == nil {
                    dragState = TabDragState(
                        id: tab.id,
                        order: tabManager.tabs.map(\.id),
                        frames: rowFrames,
                        targetSlot: tabManager.tabs.firstIndex { $0.id == tab.id } ?? 0
                    )
                }
                dragState?.offsetY = value.translation.height
                guard let drag = dragState else { return }

                // Leaving the card horizontally (with a little margin) turns
                // the reorder into a move-to-window drag; coming back turns
                // it into a reorder again.
                let cardWidth = drag.frames[drag.id]?.width ?? 0
                let detached = value.location.x < -Self.detachMargin
                    || value.location.x > cardWidth + Self.detachMargin
                if detached != drag.detached {
                    withAnimation(.snappy(duration: 0.2)) {
                        dragState?.detached = detached
                        if detached { dragState?.targetSlot = drag.sourceIndex }
                    }
                    if !detached {
                        SidebarDragGhost.shared.hide()
                        SidebarSplitDropOverlay.shared.hide()
                    }
                }

                if detached {
                    let mouse = NSEvent.mouseLocation
                    let splitTarget = tabManager.splitDropTarget(for: tab, at: mouse)
                    dragState?.splitDropTarget = splitTarget

                    if let splitTarget {
                        dragState?.dropTarget = nil
                        SidebarSplitDropOverlay.shared.show(rectInScreen: splitTarget.highlightRectInScreen)
                        SidebarDragGhost.shared.show(
                            title: tab.displayTitle,
                            hint: "Split \(splitTarget.zone.rawValue)",
                            at: mouse
                        )
                    } else {
                        SidebarSplitDropOverlay.shared.hide()
                        let target = tabManager.dropTargetWindow(for: tab, at: mouse)
                        dragState?.dropTarget = target
                        let hint: String
                        if let target {
                            hint = "Move to \"\(target.title)\""
                        } else if tabManager.tabs.count <= 1 {
                            hint = "Already its own window"
                        } else {
                            hint = "Open in new window"
                        }
                        SidebarDragGhost.shared.show(title: tab.displayTitle, hint: hint, at: mouse)
                    }
                } else {
                    let slot = targetSlot(for: drag)
                    if slot != drag.targetSlot {
                        withAnimation(.snappy(duration: 0.2)) {
                            dragState?.targetSlot = slot
                        }
                    }
                }
            }
            .onEnded { _ in
                if dragState?.detached == true {
                    dropOutsideSidebar(tab)
                } else {
                    settleDrag()
                }
            }
    }

    /// Points the cursor may stray past the card's edge before the drag
    /// becomes a move-to-window drag.
    private static let detachMargin: CGFloat = 24

    /// Release outside the sidebar: move into the window under the cursor
    /// or, failing that, pop the tab out into a new window there.
    private func dropOutsideSidebar(_ tab: SidebarTabManager.TabItem) {
        SidebarDragGhost.shared.hide()
        SidebarSplitDropOverlay.shared.hide()
        let splitTarget = dragState?.splitDropTarget
        let target = dragState?.dropTarget
        dragState = nil
        let mouse = NSEvent.mouseLocation
        if let splitTarget {
            tabManager.dropTabIntoSplit(tab, target: splitTarget)
        } else if let target {
            tabManager.moveTab(tab, to: target)
        } else {
            tabManager.moveTabToNewWindow(tab, at: mouse)
        }
    }

    /// The dragged card's final position, from its visual center against
    /// the other cards' snapshot midpoints.
    private func targetSlot(for drag: TabDragState) -> Int {
        guard let base = drag.frames[drag.id] else { return drag.sourceIndex }
        let center = base.midY + drag.offsetY
        return drag.order
            .filter { $0 != drag.id }
            .compactMap { drag.frames[$0] }
            .count { $0.midY < center }
    }

    /// Release: glide the card into its slot, then commit the new order —
    /// visually a no-op, since the settled offsets already match it.
    private func settleDrag() {
        guard let drag = dragState, !drag.settling else { return }

        let source = drag.sourceIndex
        let others = drag.order.filter { $0 != drag.id }.compactMap { drag.frames[$0] }
        var settleY: CGFloat = 0
        if let base = drag.frames[drag.id] {
            if drag.targetSlot < source, drag.targetSlot < others.count {
                settleY = others[drag.targetSlot].minY - base.minY
            } else if drag.targetSlot > source, drag.targetSlot - 1 < others.count {
                settleY = others[drag.targetSlot - 1].maxY - base.height - base.minY
            }
        }

        // One glide: the card slides into its slot while the lift (scale
        // and shadow) comes down with it. The commit runs from the
        // animation's own completion, so there's no timer gap between
        // settling and the model update.
        if #available(macOS 14.0, *) {
            withAnimation(.snappy(duration: 0.2)) {
                dragState?.settling = true
                dragState?.offsetY = settleY
            } completion: {
                finishDrag()
            }
        } else {
            // No completion callback pre-14: use a curve that ends exactly
            // at its duration and commit right then.
            withAnimation(.easeOut(duration: 0.2)) {
                dragState?.settling = true
                dragState?.offsetY = settleY
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                finishDrag()
            }
        }
    }

    private func finishDrag() {
        guard let drag = dragState else { return }
        let source = drag.sourceIndex
        let insertIndex = drag.targetSlot < source ? drag.targetSlot : drag.targetSlot + 1
        // Clear the drag and commit in the same update: the new base
        // layout lands exactly where the settled offsets were.
        dragState = nil
        tabManager.commitDrag(drag.id, insertAt: insertIndex)
    }
}

// MARK: - Drag Support

/// An in-flight drag-to-reorder. Order and frames are snapshotted at drag
/// start so the math runs against stable geometry while offsets animate.
private struct TabDragState {
    let id: ObjectIdentifier
    /// Tab IDs in visual order at drag start.
    let order: [ObjectIdentifier]
    /// Card frames at drag start, in the list coordinate space.
    let frames: [ObjectIdentifier: CGRect]
    /// The dragged card's live offset from its base position.
    var offsetY: CGFloat = 0
    /// True once the cursor has left the sidebar column: the drag is now a
    /// move-to-window drag rather than a reorder.
    var detached = false
    /// The other window under the cursor while detached, if any.
    var dropTarget: SidebarTabManager.WindowTarget?
    /// The terminal split pane drop zone under the cursor while detached, if any.
    var splitDropTarget: SidebarTabManager.SplitDropTarget?
    /// The position the dragged card would land at right now (0-based
    /// index in the final order).
    var targetSlot: Int
    /// True while the card glides into its slot after release; input is
    /// ignored until the pending commit lands.
    var settling = false

    var sourceIndex: Int { order.firstIndex(of: id) ?? 0 }
    var draggedHeight: CGFloat { frames[id]?.height ?? 0 }
}

/// Card frames keyed by tab ID, collected via preferences in the list's
/// named coordinate space.
private struct SidebarRowFrameKey: PreferenceKey {
    static let defaultValue: [ObjectIdentifier: CGRect] = [:]

    static func reduce(value: inout [ObjectIdentifier: CGRect], nextValue: () -> [ObjectIdentifier: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

// MARK: - SidebarTabCard

private struct SidebarTabCard: View {
    let tab: SidebarTabManager.TabItem
    let theme: SidebarTheme
    let fields: Set<SidebarField>
    var showCardBorder: Bool = true
    var dimInactive: Bool = false
    var canHibernate: Bool = false
    var onSelect: () -> Void = {}
    var onHibernate: () -> Void = {}

    @State private var hoverDirectory = false
    @State private var isHoveringCard = false
    @State private var isHoveringHibernate = false

    private static let cardRadius: CGFloat = 8

    /// The accent color for the left border strip.
    /// When dimming is enabled, inactive tabs use reduced opacity for a gentle dim.
    /// When no color is set (.none), the strip is fully transparent.
    private var accentColor: Color {
        if let nsColor = tab.tabColor.displayColor {
            let base = Color(nsColor: nsColor)
            return (dimInactive && !tab.isSelected) ? base.opacity(0.55) : base
        }
        return .clear
    }

    /// The border color for the thin card border — always neutral gray.
    private var cardBorderColor: Color {
        Color(nsColor: .separatorColor).opacity(0.3)
    }

    var body: some View {
        HStack(spacing: 0) {
            // Left color accent strip + main clickable selection region
            HStack(spacing: 0) {
                UnevenRoundedRectangle(
                    topLeadingRadius: Self.cardRadius,
                    bottomLeadingRadius: Self.cardRadius,
                    bottomTrailingRadius: 0,
                    topTrailingRadius: 0
                )
                .fill(accentColor)
                .frame(width: 5)

                VStack(alignment: .leading, spacing: 4) {
                    // Title (always shown — attention dot lives here)
                    if fields.contains(.title) {
                        HStack(spacing: 6) {
                            if tab.isPinned {
                                Image(systemName: "pin.fill")
                                    .font(.system(size: 8))
                                    .foregroundColor(theme.secondaryText)
                            }

                            Text(tab.displayTitle)
                                .font(.system(size: 12, weight: tab.isSelected ? .semibold : .regular))
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .foregroundColor(tab.isSelected ? theme.foreground : theme.secondaryText)

                            Spacer(minLength: 4)

                            if tab.paneCount > 1 {
                                PaneCountBadge(count: tab.paneCount, color: theme.secondaryText)
                            }

                            if tab.needsAttention {
                                Circle()
                                    .fill(theme.attentionColor)
                                    .frame(width: 8, height: 8)
                            }
                        }
                    }

                    // Directory name
                    if fields.contains(.directory), let dir = tab.directoryName {
                        HStack(spacing: 4) {
                            Image(systemName: "folder")
                                .font(.system(size: 9))
                                .foregroundColor(theme.secondaryText)
                            Text(dir)
                                .font(.system(size: 10))
                                .foregroundColor(theme.secondaryText)
                                .underline(hoverDirectory)
                                .lineLimit(1)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            guard let pwd = tab.pwd else { return }
                            NSWorkspace.shared.open(URL(fileURLWithPath: pwd, isDirectory: true))
                        }
                        .help(tab.pwd.map { "Open \($0) in Finder" } ?? "")
                        .onHover { hovering in
                            hoverDirectory = hovering
                            if hovering {
                                NSCursor.pointingHand.push()
                            } else {
                                NSCursor.pop()
                            }
                        }
                        .onDisappear {
                            // Balance the cursor stack if we vanish while hovered.
                            if hoverDirectory { NSCursor.pop() }
                        }
                    }

                    // Git branch
                    if fields.contains(.gitBranch), let branch = tab.gitBranch {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.triangle.branch")
                                .font(.system(size: 9))
                                .foregroundColor(theme.secondaryText)
                            Text(branch)
                                .font(.system(size: 10))
                                .foregroundColor(theme.secondaryText)
                                .lineLimit(1)
                        }
                    }

                    // Status entries
                    if fields.contains(.status), !tab.statusEntries.isEmpty {
                        ForEach(tab.statusEntries, id: \.key) { entry in
                            HStack(spacing: 4) {
                                if let icon = entry.icon {
                                    Image(systemName: icon)
                                        .font(.system(size: 9))
                                        .foregroundColor(theme.secondaryText)
                                }
                                Text(entry.value)
                                    .font(.system(size: 10))
                                    .foregroundColor(theme.secondaryText)
                                    .lineLimit(1)
                            }
                        }
                    }
                }
                .padding(.vertical, 8)
                .padding(.leading, 8)
                .padding(.trailing, 4)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture {
                onSelect()
            }

            // Always-visible direct hibernate button outside the selection tap gesture.
            Button(action: onHibernate) {
                Image(systemName: "moon.zzz")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(isHoveringHibernate && canHibernate ? theme.foreground : theme.secondaryText)
                    .frame(width: 24, height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 5)
                            .fill(isHoveringHibernate && canHibernate ? theme.secondaryText.opacity(0.22) : Color.clear)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canHibernate)
            .opacity(canHibernate ? (isHoveringCard || isHoveringHibernate ? 1.0 : 0.6) : 0.22)
            .padding(.trailing, 6)
            .onHover { isHoveringHibernate = $0 }
            .help(canHibernate ? "Hibernate tab (0% CPU/RAM)" : "Open another tab to hibernate this one")
        }
        .clipShape(RoundedRectangle(cornerRadius: Self.cardRadius))
        .background(
            RoundedRectangle(cornerRadius: Self.cardRadius)
                .fill(tab.isSelected ? theme.activeTabBackground : Color.clear)
        )
        .overlay(
            Group {
                if showCardBorder {
                    RoundedRectangle(cornerRadius: Self.cardRadius)
                        .strokeBorder(cardBorderColor, lineWidth: 1)
                }
            }
        )
        .onHover { hovering in
            isHoveringCard = hovering
        }
    }
}

// MARK: - PaneCountBadge

private struct PaneCountBadge: View {
    let count: Int
    let color: Color

    var body: some View {
        HStack(spacing: 2) {
            Image(systemName: "rectangle.split.2x1")
                .font(.system(size: 8))
            Text("\(count)")
                .font(.system(size: 9, weight: .medium))
        }
        .foregroundColor(color)
        .padding(.horizontal, 4)
        .padding(.vertical, 1)
        .background(color.opacity(0.14))
        .clipShape(Capsule())
    }
}

// MARK: - SidebarHibernatedCard

private struct SidebarHibernatedCard: View {
    let tab: TabHibernationStore.HibernatedTab
    let theme: SidebarTheme
    let fields: Set<SidebarField>
    var showCardBorder: Bool = true
    var onWake: () -> Void
    var onDiscard: () -> Void

    @State private var isHovering = false
    @State private var isHoveringDiscard = false

    private static let cardRadius: CGFloat = 8

    private var accentColor: Color {
        if let nsColor = tab.tabColor.displayColor {
            return Color(nsColor: nsColor).opacity(0.45)
        }
        return .clear
    }

    private var cardBorderColor: Color {
        Color(nsColor: .separatorColor).opacity(0.22)
    }

    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: 0) {
                UnevenRoundedRectangle(
                    topLeadingRadius: Self.cardRadius,
                    bottomLeadingRadius: Self.cardRadius,
                    bottomTrailingRadius: 0,
                    topTrailingRadius: 0
                )
                .fill(accentColor)
                .frame(width: 5)

                VStack(alignment: .leading, spacing: 4) {
                    if fields.contains(.title) {
                        HStack(spacing: 5) {
                            Image(systemName: "moon.zzz.fill")
                                .font(.system(size: 9))
                                .foregroundColor(theme.secondaryText)

                            Text(tab.displayTitle)
                                .font(.system(size: 12, weight: .regular))
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .foregroundColor(theme.secondaryText)

                            Spacer(minLength: 4)

                            if tab.paneCount > 1 {
                                PaneCountBadge(count: tab.paneCount, color: theme.secondaryText)
                            }
                        }
                    }

                    if fields.contains(.directory), let dir = tab.directoryName {
                        HStack(spacing: 4) {
                            Image(systemName: "folder")
                                .font(.system(size: 9))
                                .foregroundColor(theme.secondaryText)
                            Text(dir)
                                .font(.system(size: 10))
                                .foregroundColor(theme.secondaryText)
                                .lineLimit(1)
                        }
                    }

                    if fields.contains(.gitBranch), let branch = tab.gitBranch {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.triangle.branch")
                                .font(.system(size: 9))
                                .foregroundColor(theme.secondaryText)
                            Text(branch)
                                .font(.system(size: 10))
                                .foregroundColor(theme.secondaryText)
                                .lineLimit(1)
                        }
                    }

                    if let resumeSummary = tab.resumeSummary {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.clockwise.circle.fill")
                                .font(.system(size: 9))
                                .foregroundColor(theme.attentionColor)
                            Text(resumeSummary)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundColor(theme.foreground.opacity(0.8))
                                .lineLimit(1)
                        }
                    }
                }
                .padding(.vertical, 7)
                .padding(.leading, 8)
                .padding(.trailing, 4)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture {
                onWake()
            }

            Button(action: onDiscard) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundColor(isHoveringDiscard ? theme.foreground : theme.secondaryText)
                    .frame(width: 22, height: 22)
                    .background(
                        RoundedRectangle(cornerRadius: 5)
                            .fill(isHoveringDiscard ? theme.secondaryText.opacity(0.22) : Color.clear)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(isHovering || isHoveringDiscard ? 0.9 : 0.45)
            .padding(.trailing, 6)
            .onHover { isHoveringDiscard = $0 }
            .help("Discard sleeping tab")
        }
        .opacity(isHovering ? 0.95 : 0.75)
        .clipShape(RoundedRectangle(cornerRadius: Self.cardRadius))
        .background(
            RoundedRectangle(cornerRadius: Self.cardRadius)
                .fill(isHovering ? theme.activeTabBackground.opacity(0.4) : Color.clear)
        )
        .overlay(
            Group {
                if showCardBorder {
                    RoundedRectangle(cornerRadius: Self.cardRadius)
                        .strokeBorder(cardBorderColor, lineWidth: 1)
                }
            }
        )
        .onHover { isHovering = $0 }
        .help("Click to wake terminal")
    }
}
