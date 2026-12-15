import Foundation
import Testing
@testable import Ghostty

@Suite
@MainActor
struct TabGroupStoreTests {
    @Test func createRenameColorAndCollapseGroup() {
        let store = TabGroupStore(observeNotifications: false)
        let keyObj = NSObject()
        let key = ObjectIdentifier(keyObj)

        let group = store.createGroupForTesting(name: "Backend", color: .blue, key: key)
        #expect(store.groups(for: key).count == 1)
        #expect(group.name == "Backend")
        #expect(group.color == .blue)
        #expect(!group.isCollapsed)

        store.renameGroup(id: group.id, to: "API Services", in: key)
        store.setGroupColor(id: group.id, to: .green, in: key)
        store.toggleCollapse(groupId: group.id, in: key)

        let updated = store.groups(for: key).first
        #expect(updated?.name == "API Services")
        #expect(updated?.color == .green)
        #expect(updated?.isCollapsed == true)
    }

    @Test func assignUngroupAndDeleteGroupPreservingMembershipCleanup() {
        let store = TabGroupStore(observeNotifications: false)
        let keyObj = NSObject()
        let win1Obj = NSObject()
        let win2Obj = NSObject()
        withExtendedLifetime((keyObj, win1Obj, win2Obj)) {
            let key = ObjectIdentifier(keyObj)
            let win1 = ObjectIdentifier(win1Obj)
            let win2 = ObjectIdentifier(win2Obj)

            let group = store.createGroupForTesting(name: "Frontend", color: .purple, key: key)
            store.assign(windowID: win1, to: group.id)
            store.assign(windowID: win2, to: group.id)

            #expect(store.groupId(forWindow: win1) == group.id)
            #expect(store.groupId(forWindow: win2) == group.id)

            store.assign(windowID: win1, to: nil)
            #expect(store.groupId(forWindow: win1) == nil)
            #expect(store.groupId(forWindow: win2) == group.id)

            store.deleteGroup(id: group.id, in: key)
            #expect(store.groups(for: key).isEmpty)
            #expect(store.groupId(forWindow: win2) == nil)
        }
    }

    @Test func pruneEmptyBucketsRemovesOrphanedGroupsAndAssignments() {
        let store = TabGroupStore(observeNotifications: false)
        let keyObj = NSObject()
        let winObj = NSObject()
        withExtendedLifetime((keyObj, winObj)) {
            let key = ObjectIdentifier(keyObj)
            let win = ObjectIdentifier(winObj)

            let group = store.createGroupForTesting(name: "Temp", color: .orange, key: key)
            store.assign(windowID: win, to: group.id)
            #expect(store.groupId(forWindow: win) == group.id)

            store.pruneEmptyBuckets()
            #expect(store.groups(for: key).isEmpty)
            #expect(store.groupId(forWindow: win) == nil)
        }
    }
}
