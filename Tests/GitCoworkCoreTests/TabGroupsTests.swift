import Foundation
import Testing
@testable import GitCoworkCore

@Suite struct TabGroupsTests {
    @Test func newGroupsTakeAnUnusedColor() {
        #expect(TabGroups.nextColor(used: []) == .grey)
        #expect(TabGroups.nextColor(used: [.grey, .blue]) == .red)
        // All taken once: the first again; then the one used least.
        #expect(TabGroups.nextColor(used: TabGroupColor.allCases) == .grey)
        #expect(TabGroups.nextColor(used: TabGroupColor.allCases + [.grey]) == .blue)
    }

    @Test func groupsStayInOnePiece() {
        #expect(TabGroups.contiguous(["a", "a", nil, "b"]) == ["a", "a", nil, "b"])
        #expect(TabGroups.contiguous(["a", nil, "a", "a"]) == ["a", nil, nil, nil])
        #expect(TabGroups.contiguous(["a", "b", "a"]) == ["a", "b", nil])
        #expect(TabGroups.contiguous([]) == [])
    }

    @Test func aNewTabJoinsTheGroupOnItsLeft() {
        // The new tab is at the index, already in the row.
        #expect(TabGroups.groupForNewTab(at: 1, in: ["a", nil]) == "a")
        #expect(TabGroups.groupForNewTab(at: 2, in: ["a", "a", nil, "a"]) == "a")
        #expect(TabGroups.groupForNewTab(at: 1, in: [nil, nil, "a"]) == nil)
        #expect(TabGroups.groupForNewTab(at: 0, in: [nil, "a"]) == nil)
    }

    @Test func leavingAGroupMovesPastItsLastTab() {
        #expect(TabGroups.indexLeavingGroup(0, in: ["a", "a", "a", nil]) == 2)
        #expect(TabGroups.indexLeavingGroup(2, in: ["a", "a", "a", nil]) == 2)
        #expect(TabGroups.indexLeavingGroup(1, in: [nil, "a", "a", "b"]) == 2)
        #expect(TabGroups.indexLeavingGroup(0, in: [nil, "a"]) == 0)
    }

    @Test func droppedBetweenTwoTabsOfAGroupJoinsIt() {
        #expect(TabGroups.dropGroup(left: "a", right: "a", current: nil, alone: false, lean: 0, buffer: 25) == "a")
        #expect(TabGroups.dropGroup(left: "a", right: "a", current: "b", alone: true, lean: -40, buffer: 25) == "a")
        #expect(TabGroups.dropGroup(left: nil, right: nil, current: "a", alone: false, lean: 0, buffer: 25) == nil)
    }

    @Test func atAGroupsEdgeTheLeanDecides() {
        // Left: a group, right: an ungrouped tab.
        #expect(TabGroups.dropGroup(left: "a", right: nil, current: nil, alone: false, lean: -30, buffer: 25) == "a")
        #expect(TabGroups.dropGroup(left: "a", right: nil, current: nil, alone: false, lean: 0, buffer: 25) == nil)
        #expect(TabGroups.dropGroup(left: "a", right: nil, current: "a", alone: false, lean: 30, buffer: 25) == nil)
        // In between, a tab stays in its group.
        #expect(TabGroups.dropGroup(left: "a", right: nil, current: "a", alone: false, lean: 10, buffer: 25) == "a")
        // Right: a group's first tab; past the end of the row there is none.
        #expect(TabGroups.dropGroup(left: nil, right: "b", current: nil, alone: false, lean: 30, buffer: 25) == "b")
        #expect(TabGroups.dropGroup(left: nil, right: "b", current: "b", alone: false, lean: -30, buffer: 25) == nil)
        #expect(TabGroups.dropGroup(left: "a", right: "b", current: "b", alone: false, lean: -30, buffer: 25) == "a")
    }

    @Test func aGroupsOnlyTabTakesItAlong() {
        #expect(TabGroups.dropGroup(left: nil, right: nil, current: "a", alone: true, lean: 0, buffer: 25) == "a")
        #expect(TabGroups.dropGroup(left: "b", right: nil, current: "a", alone: true, lean: 5, buffer: 25) == "a")
        #expect(TabGroups.dropGroup(left: "b", right: nil, current: "a", alone: true, lean: -30, buffer: 25) == "b")
        #expect(TabGroups.dropGroup(left: "b", right: nil, current: "a", alone: true, lean: 30, buffer: 25) == "a")
    }

    @Test func rowPutsEachLabelBeforeItsGroup() {
        let row: [String?] = [nil, "a", "a", "b", nil]
        #expect(TabGroups.items(row) == [.tab(0), .label("a"), .tab(1), .tab(2), .label("b"), .tab(3), .tab(4)])
        let width = { (g: String) in g == "a" ? 30.0 : 10.0 }
        #expect(TabGroups.positions(row, tabWidth: 100, spacing: 2, labelWidth: width) == [0, 102, 134, 236, 338, 350, 452])
        #expect(TabGroups.slots(row, tabWidth: 100, spacing: 2, labelWidth: width) == [0, 134, 236, 350, 452])
    }

    @Test func nearestSlotWhenSlotsDiffer() {
        let slots: [Double] = [0, 134, 236, 350]
        #expect(TabReorder.target(from: 0, leadingEdge: 60, slots: slots) == 0)
        #expect(TabReorder.target(from: 0, leadingEdge: 70, slots: slots) == 1)
        #expect(TabReorder.target(from: 3, leadingEdge: -500, slots: slots) == 0)
        #expect(TabReorder.target(from: 0, leadingEdge: 900, slots: slots) == 3)
        #expect(TabReorder.target(from: 2, leadingEdge: 10, slots: []) == 2)
    }

    @Test func draggingIntoAndOutOfAGroup() {
        // Tabs 100 wide, 2 apart; "a"'s label 30 wide: slots 0, 134, 236, 338.
        let row: [String?] = [nil, "a", "a", nil]
        let slots = TabGroups.slots(row, tabWidth: 100, spacing: 2, labelWidth: { _ in 30 })
        let drop = { (from: Int, x: Double) in TabGroups.drop(row: row, from: from, leadingEdge: x, slots: slots, buffer: 25) }
        // The first tab, dragged between the group's two tabs: joins it.
        #expect(drop(0, 140) == (1, "a"))
        // Dragged behind the group: joins when it leans into the group, else not.
        #expect(drop(0, 200) == (2, "a"))
        #expect(drop(0, 236) == (2, nil))
        // The last tab leaning into the group's end joins; held level, it stays out.
        #expect(drop(3, 300) == (3, "a"))
        #expect(drop(3, 338) == (3, nil))
        // The group's last tab, pulled a little right: stays; further: leaves.
        #expect(drop(2, 250) == (2, "a"))
        #expect(drop(2, 270) == (2, nil))
        #expect(drop(2, 380) == (3, nil))
        // Past the end of the row: no tab on the right, it leaves.
        #expect(drop(3, 400) == (3, nil))
    }

    @Test func labelsStepAsideWithTheirTabs() {
        // Dragging tab 0 to 2: the label before tab 2 moves along with it.
        #expect(TabGroups.labelShift(first: 2, from: 0, to: 2) == -1)
        // Dragging tab 3 to 1: the tab lands right after tab 1's label, which stays.
        #expect(TabGroups.labelShift(first: 1, from: 3, to: 1) == 0)
        #expect(TabGroups.labelShift(first: 2, from: 3, to: 1) == 1)
        #expect(TabGroups.labelShift(first: 3, from: 3, to: 1) == 0)
    }

    @Test func savesAndRestoresGroupsByTab() throws {
        let a = TabTarget(path: "/a"), b = TabTarget(path: "/b"), c = TabTarget(path: "/c", workspace: "W")
        let groups = ["1": TabGroup(id: "1", title: "Work", color: .blue), "2": TabGroup(id: "2", color: .red)]
        let saved = TabGroups.saved(tabs: [a, b, c], row: ["1", nil, "1"], groups: groups)
        #expect(saved == [SavedTabGroup(group: groups["1"]!, tabs: [a, c])])
        let data = try JSONEncoder().encode(saved)
        let back = TabGroups.restored(try JSONDecoder().decode([SavedTabGroup].self, from: data))
        #expect(back.groups == ["1": groups["1"]!])
        #expect(back.members == [a: "1", c: "1"])
    }

    @Test func unknownColorsReadAsGrey() throws {
        let json = #"[{"group":{"id":"1","title":"x","color":"teal"},"tabs":[{"path":"/a"}]}]"#
        let saved = try JSONDecoder().decode([SavedTabGroup].self, from: Data(json.utf8))
        #expect(saved.first?.group.color == .grey)
    }

    @Test func aTabInTwoSavedGroupsStaysInTheFirst() {
        let a = TabTarget(path: "/a")
        let back = TabGroups.restored([SavedTabGroup(group: TabGroup(id: "1", color: .red), tabs: [a]),
                                       SavedTabGroup(group: TabGroup(id: "2", color: .blue), tabs: [a])])
        #expect(back.members == [a: "1"])
        #expect(back.groups.count == 2)
    }
}
