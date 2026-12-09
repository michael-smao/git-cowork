import Foundation

/// The colors a tab group can have, in the order the group editor shows them.
/// Saved by name; a name this version doesn't know reads as grey.
public enum TabGroupColor: String, CaseIterable, Codable, Sendable {
    case grey, blue, red, yellow, green, pink, purple, cyan, orange

    public init(from decoder: Decoder) throws {
        let name = try decoder.singleValueContainer().decode(String.self)
        self = TabGroupColor(rawValue: name) ?? .grey
    }
}

/// Tabs that belong together: a name and a color. A group's tabs always sit
/// next to each other in the tab row, with the group's label before them.
public struct TabGroup: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    /// May be empty: the label then shows just the color.
    public var title: String
    public var color: TabGroupColor

    public init(id: String, title: String = "", color: TabGroupColor) {
        self.id = id
        self.title = title
        self.color = color
    }
}

/// A group and its tabs, in tab order, as saved for the next launch.
public struct SavedTabGroup: Codable, Hashable, Sendable {
    public var group: TabGroup
    public var tabs: [TabTarget]

    public init(group: TabGroup, tabs: [TabTarget]) {
        self.group = group
        self.tabs = tabs
    }
}

/// Tab groups in a row of tabs. A row is described by the group id of each
/// tab in order (nil: not in a group).
public enum TabGroups {
    /// The color for a new group: the first one no group has yet, else the
    /// one fewest groups have.
    public static func nextColor(used: [TabGroupColor]) -> TabGroupColor {
        TabGroupColor.allCases.min { a, b in used.count(of: a) < used.count(of: b) } ?? .grey
    }

    /// The row with every group in one piece: a group keeps the first run of
    /// tabs it has, tabs further on leave it. Needed when the row changed
    /// in ways the groups didn't follow.
    public static func contiguous(_ row: [String?]) -> [String?] {
        var done = Set<String>()
        var result = row
        for i in row.indices {
            guard let group = row[i] else { continue }
            if done.contains(group) { result[i] = nil }
            if i + 1 == row.count || row[i + 1] != group { done.insert(group) }
        }
        return result
    }

    /// The group a new tab at `index` joins: the group of the tab to its left,
    /// so a tab opened next to a grouped tab is in that group too.
    public static func groupForNewTab(at index: Int, in row: [String?]) -> String? {
        index > 0 && index - 1 < row.count ? row[index - 1] : nil
    }

    /// Where Remove from Group moves the tab at `index`: past the last tab of
    /// its group, so the group stays in one piece.
    public static func indexLeavingGroup(_ index: Int, in row: [String?]) -> Int {
        guard row.indices.contains(index), let group = row[index] else { return index }
        var last = index
        while last + 1 < row.count, row[last + 1] == group { last += 1 }
        return last
    }

    // MARK: - Dragging

    /// The group of a dragged tab let go between `left` and `right` (the
    /// groups of its new neighbours; nil for none or an ungrouped tab).
    /// Between two tabs of one group it joins that group. At a group's edge
    /// it goes with the side it leans to by at least `buffer` (`lean` is how
    /// far its leading edge is right of its slot); in between it keeps the
    /// group it is in when that is one of the two, else none. A tab that is
    /// its group's only one keeps the group wherever it doesn't join another.
    public static func dropGroup(left: String?, right: String?, current: String?, alone: Bool,
                                 lean: Double, buffer: Double) -> String? {
        let own = alone ? current : nil
        if left == right { return left ?? own }
        if lean <= -buffer { return left ?? own }
        if lean >= buffer { return right ?? own }
        if let current, current == left || current == right || alone { return current }
        return nil
    }

    /// Where a tab dragged from `from` lands: the slot nearest its leading
    /// edge (`slots`: each tab's leading x in the row as laid out), and the
    /// group it is in there. `buffer` is how far it must lean into a side.
    public static func drop(row: [String?], from: Int, leadingEdge x: Double, slots: [Double],
                            buffer: Double) -> (to: Int, group: String?) {
        guard row.indices.contains(from), slots.count == row.count else { return (from, nil) }
        let to = TabReorder.target(from: from, leadingEdge: x, slots: slots)
        let moved = TabReorder.moved(row, from: from, to: to)
        let current = row[from]
        let alone = current != nil && row.count(of: current) == 1
        let group = dropGroup(left: to > 0 ? moved[to - 1] : nil, right: to + 1 < moved.count ? moved[to + 1] : nil,
                              current: current, alone: alone, lean: x - slots[to], buffer: buffer)
        return (to, group)
    }

    /// How many slots the label before tab `first` steps aside while the tab
    /// from `from` hovers over `to`: with its tab, except when the dragged
    /// tab lands right behind it.
    public static func labelShift(first: Int, from: Int, to: Int) -> Int {
        if first == from || (to < from && first == to) { return 0 }
        return TabReorder.shift(of: first, from: from, to: to)
    }

    // MARK: - Layout

    /// What the row shows, in order: each group's label right before its first tab.
    public enum Item: Equatable, Sendable {
        case label(String)
        case tab(Int)
    }

    public static func items(_ row: [String?]) -> [Item] {
        var items: [Item] = []
        for (i, group) in row.enumerated() {
            if let group, i == 0 || row[i - 1] != group { items.append(.label(group)) }
            items.append(.tab(i))
        }
        return items
    }

    /// The leading x of each of `items(row)`, from 0 with `spacing` between them.
    public static func positions(_ row: [String?], tabWidth: Double, spacing: Double,
                                 labelWidth: (String) -> Double) -> [Double] {
        var x = 0.0
        return items(row).map { item in
            defer {
                switch item {
                case .label(let group): x += labelWidth(group) + spacing
                case .tab: x += tabWidth + spacing
                }
            }
            return x
        }
    }

    /// Each tab's leading x, for dragging.
    public static func slots(_ row: [String?], tabWidth: Double, spacing: Double,
                             labelWidth: (String) -> Double) -> [Double] {
        zip(items(row), positions(row, tabWidth: tabWidth, spacing: spacing, labelWidth: labelWidth))
            .compactMap { item, x in if case .tab = item { x } else { nil } }
    }

    // MARK: - Saving

    /// The groups with their tabs in tab order, for the next launch. `row`
    /// holds each of `tabs`' group.
    public static func saved(tabs: [TabTarget], row: [String?], groups: [String: TabGroup]) -> [SavedTabGroup] {
        var result: [SavedTabGroup] = []
        for (tab, id) in zip(tabs, row) {
            guard let id, let group = groups[id] else { continue }
            if let i = result.firstIndex(where: { $0.group.id == id }) {
                result[i].tabs.append(tab)
            } else {
                result.append(SavedTabGroup(group: group, tabs: [tab]))
            }
        }
        return result
    }

    /// The saved groups again, and which group each tab is in. A tab listed
    /// twice stays in the first group.
    public static func restored(_ saved: [SavedTabGroup]) -> (groups: [String: TabGroup], members: [TabTarget: String]) {
        var groups: [String: TabGroup] = [:]
        var members: [TabTarget: String] = [:]
        for entry in saved where groups[entry.group.id] == nil {
            groups[entry.group.id] = entry.group
            for tab in entry.tabs where members[tab] == nil { members[tab] = entry.group.id }
        }
        return (groups, members)
    }
}

private extension Array where Element: Equatable {
    func count(of element: Element) -> Int { reduce(0) { $0 + ($1 == element ? 1 : 0) } }
}
