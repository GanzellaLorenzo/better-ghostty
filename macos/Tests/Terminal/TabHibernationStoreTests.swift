import Foundation
import Testing
@testable import Ghostty

@Suite
@MainActor
struct TabHibernationStoreTests {
    private func makeTab(
        id: UUID = UUID(),
        title: String = "zsh",
        pwd: String? = "/Users/dev/project",
        paneCount: Int = 1
    ) -> TabHibernationStore.HibernatedTab {
        TabHibernationStore.HibernatedTab(
            id: id,
            title: title,
            titleOverride: nil,
            pwd: pwd,
            gitBranch: "main",
            tabColor: .blue,
            paneCount: paneCount,
            focusedSurfaceId: nil,
            splitTreeData: Data(),
            originalIndex: 0,
            hibernatedAt: Date()
        )
    }

    @Test func hibernatedTabDisplayTitleAndDirectory() {
        let bellTab = makeTab(title: "\u{1F514} build finished", pwd: "/tmp/better-ghostty")
        #expect(bellTab.displayTitle == "build finished")
        #expect(bellTab.directoryName == "better-ghostty")

        let emptyTab = makeTab(title: "", pwd: nil)
        #expect(emptyTab.displayTitle == "Terminal")
        #expect(emptyTab.directoryName == nil)
    }

    @Test func addRemoveAndClearTabs() {
        let store = TabHibernationStore(observeNotifications: false)
        let keyObj = NSObject()
        let key = ObjectIdentifier(keyObj)

        let v0 = store.version
        let tab1 = makeTab(title: "tab-1")
        let tab2 = makeTab(title: "tab-2")

        store.addForTesting(tab1, key: key)
        store.addForTesting(tab2, key: key)
        #expect(store.hibernatedTabs(for: key) == [tab1, tab2])
        #expect(store.version > v0)

        let removed = store.remove(id: tab1.id, from: key)
        #expect(removed == tab1)
        #expect(store.hibernatedTabs(for: key) == [tab2])

        store.removeAll(for: key)
        #expect(store.hibernatedTabs(for: key).isEmpty)
    }

    @Test func pinningAndWindowStateCleanup() {
        let store = TabHibernationStore(observeNotifications: false)
        let winObj = NSObject()
        let wid = ObjectIdentifier(winObj)

        #expect(!store.isPinned(wid))
        store.togglePin(wid)
        #expect(store.isPinned(wid))

        store.togglePin(wid)
        #expect(!store.isPinned(wid))

        store.togglePin(wid)
        #expect(store.isPinned(wid))
        store.clearWindowState(wid)
        #expect(!store.isPinned(wid))
    }

    @Test func autoHibernateEligibilityRules() {
        let store = TabHibernationStore(observeNotifications: false)
        let winObj = NSObject()
        let wid = ObjectIdentifier(winObj)
        let t0 = Date(timeIntervalSince1970: 1_000_000)

        // Disabled threshold
        #expect(!store.isEligibleForAutoHibernate(
            windowID: wid,
            isSelected: false,
            hasRunningProcess: false,
            now: t0,
            thresholdMinutes: 0
        ))

        // First observation seeds activity timestamp and waits full idle window
        #expect(!store.isEligibleForAutoHibernate(
            windowID: wid,
            isSelected: false,
            hasRunningProcess: false,
            now: t0,
            thresholdMinutes: 5
        ))

        // Before threshold
        #expect(!store.isEligibleForAutoHibernate(
            windowID: wid,
            isSelected: false,
            hasRunningProcess: false,
            now: t0.addingTimeInterval(299),
            thresholdMinutes: 5
        ))

        // At threshold -> eligible
        #expect(store.isEligibleForAutoHibernate(
            windowID: wid,
            isSelected: false,
            hasRunningProcess: false,
            now: t0.addingTimeInterval(300),
            thresholdMinutes: 5
        ))

        // Selected tab or running foreground process must not auto-hibernate
        #expect(!store.isEligibleForAutoHibernate(
            windowID: wid,
            isSelected: true,
            hasRunningProcess: false,
            now: t0.addingTimeInterval(600),
            thresholdMinutes: 5
        ))
        #expect(!store.isEligibleForAutoHibernate(
            windowID: wid,
            isSelected: false,
            hasRunningProcess: true,
            now: t0.addingTimeInterval(600),
            thresholdMinutes: 5
        ))

        // Pinned tab must not auto-hibernate
        store.togglePin(wid)
        #expect(!store.isEligibleForAutoHibernate(
            windowID: wid,
            isSelected: false,
            hasRunningProcess: false,
            now: t0.addingTimeInterval(600),
            thresholdMinutes: 5
        ))
    }

    @Test func pruneEmptyBucketsRemovesOrphanedEntries() {
        let store = TabHibernationStore(observeNotifications: false)
        let keyObj = NSObject()
        let key = ObjectIdentifier(keyObj)

        store.addForTesting(makeTab(title: "orphan"), key: key)
        #expect(store.hibernatedTabs(for: key).count == 1)

        // addForTesting creates an orphaned bucket (no tabGroup and no fallbackWindow)
        store.pruneEmptyBuckets()
        #expect(store.hibernatedTabs(for: key).isEmpty)
    }
}
