import AppKit
import GitCoworkCore
import SwiftUI

/// What a tab shows: the repo name, plus the folder for a linked worktree.
/// In a workspace tab the workspace's name comes first: "Acme · api · fix-2".
struct RepoTabLabel: Equatable {
    /// The repository; empty in a workspace tab that shows none yet.
    var name: String
    var worktree: String?
    var workspace: String?

    var symbol: String {
        if workspace != nil { return WorkspaceStyle.symbol }
        return worktree == nil ? "folder" : "arrow.triangle.branch"
    }

    /// The tab's main text, which keeps its room the longest.
    var tabName: String { workspace ?? name }

    /// The quieter text after it.
    var tabDetail: String? {
        let parts = (workspace == nil ? [worktree] : [name, worktree]).compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Everything in one line, for the window title.
    var title: String { ([tabName] + [tabDetail].compactMap { $0 }).joined(separator: " · ") }

    /// The same label in a tab that shows the workspace `name` (nil: none).
    func inWorkspace(_ name: String?) -> RepoTabLabel {
        var label = self
        label.workspace = name
        return label
    }
}

/// Repo tabs, GitKraken style. Every repo window is still one tab of a native
/// NSWindow tab group, but the native tab bar is hidden: AppKit only shows it
/// from the second tab on (or after a remembered View > Show Tab Bar), and
/// then below the toolbar. Instead each window draws `RepoTabStrip` in the
/// title row next to the traffic lights, listing its group's windows.
///
/// This tracks the windows and bumps `version` when a tab is added, closed,
/// moved, selected, renamed or grouped; the strips read it to redraw. Only
/// notifications and KVO, no timers.
///
/// Tab groups: each window's tabs can be put in named, colored groups, whose
/// tabs sit next to each other. A group belongs to one window's row.
@MainActor @Observable
final class RepoTabs {
    static let shared = RepoTabs()

    private(set) var version = 0
    /// The group whose editor is open (right after Add Tab to New Group, or a click on its label).
    var editing: String?

    /// The group each tab is in, and every group's name and color.
    @ObservationIgnored private var groupOf: [ObjectIdentifier: String] = [:]
    @ObservationIgnored private(set) var groups: [String: TabGroup] = [:]
    /// The row (native tab group) each tab was last seen in. A tab new to a
    /// row joins the group on its left; alone in a new window it is in none.
    @ObservationIgnored private var placedIn: [ObjectIdentifier: ObjectIdentifier] = [:]
    /// While the last session reopens: its tabs, and the group each was in.
    /// They keep that group wherever AppKit puts them on the way.
    @ObservationIgnored private var restoring: (tabs: Set<TabTarget>, groups: [TabTarget: String])?

    @ObservationIgnored private var labels: [ObjectIdentifier: RepoTabLabel] = [:]
    @ObservationIgnored private var windowObservers: [ObjectIdentifier: [NSKeyValueObservation]] = [:]
    @ObservationIgnored private var groupObservers: [ObjectIdentifier: [NSKeyValueObservation]] = [:]
    @ObservationIgnored private var tracked: [ObjectIdentifier: Weak] = [:]
    @ObservationIgnored private var pending = false

    private struct Weak { weak var window: NSWindow? }

    private init() {
        let center = NotificationCenter.default
        for name in [NSWindow.didBecomeMainNotification, NSWindow.didBecomeKeyNotification, NSWindow.willCloseNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { note in
                let window = note.object as? NSWindow
                let closing = note.name == NSWindow.willCloseNotification
                MainActor.assumeIsolated {
                    guard let window else { return }
                    let tabs = RepoTabs.shared
                    if closing {
                        tabs.forget(ObjectIdentifier(window))
                    } else if tabs.tracked[ObjectIdentifier(window)] != nil {
                        // Right away, so the native bar never flashes on a newly selected tab.
                        Self.hideNativeTabBar(in: window)
                    }
                    tabs.setNeedsUpdate()
                }
            }
        }
    }

    /// Starts tracking a repo window and adds its tab strip.
    func install(in window: NSWindow) {
        let id = ObjectIdentifier(window)
        guard tracked[id] == nil else { return }
        tracked[id] = Weak(window: window)
        windowObservers[id] = [
            window.observe(\.title) { _, _ in Self.changed() },
            window.observe(\.tabGroup) { _, _ in Self.changed() },
        ]
        let host = TabStripHostingView(rootView: RepoTabStrip(window: WindowRef(window)))
        if let close = window.standardWindowButton(.closeButton), let zoom = window.standardWindowButton(.zoomButton),
           let bar = Self.titlebarView(of: close, in: window) {
            // The title row above the expanded toolbar, right of the traffic lights.
            host.translatesAutoresizingMaskIntoConstraints = false
            bar.addSubview(host)
            NSLayoutConstraint.activate([
                host.leadingAnchor.constraint(equalTo: zoom.trailingAnchor, constant: Theme.Space.l),
                host.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -Theme.Space.m),
                host.centerYAnchor.constraint(equalTo: close.centerYAnchor),
                host.heightAnchor.constraint(equalToConstant: RepoTabStrip.height),
            ])
        } else {
            // No title row to share: a bar of its own under the toolbar.
            let accessory = NSTitlebarAccessoryViewController()
            host.frame.size.height = RepoTabStrip.height
            accessory.view = host
            accessory.layoutAttribute = .bottom
            window.addTitlebarAccessoryViewController(accessory)
        }
        setNeedsUpdate()
    }

    func label(for window: NSWindow) -> RepoTabLabel? { labels[ObjectIdentifier(window)] }

    /// Moves a tab to `index` in its group. The selected tab stays selected,
    /// and the new order is what the next launch reopens.
    func move(_ window: NSWindow, to index: Int) {
        guard let group = window.tabGroup, let from = group.windows.firstIndex(of: window), from != index,
              group.windows.indices.contains(index) else { return }
        let selected = group.selectedWindow
        group.insertWindow(window, at: index)
        // AppKit selects another tab while it moves one.
        if let selected, group.selectedWindow !== selected { group.selectedWindow = selected }
        OpenSession.save()
        setNeedsUpdate()
    }

    /// Clears `label` when it is still the tab's: a view leaving the window
    /// must not clear the label the view replacing it has already set.
    func clearLabel(_ label: RepoTabLabel?, for window: NSWindow) {
        guard labels[ObjectIdentifier(window)] == label else { return }
        setLabel(nil, for: window)
    }

    func setLabel(_ label: RepoTabLabel?, for window: NSWindow) {
        let id = ObjectIdentifier(window)
        guard labels[id] != label else { return }
        labels[id] = label
        setNeedsUpdate()
    }

    /// Coalesces bursts (a new tab sends become-key, become-main, title and
    /// group changes at once) into one redraw.
    func setNeedsUpdate() {
        guard !pending else { return }
        pending = true
        DispatchQueue.main.async { [self] in
            pending = false
            update()
        }
    }

    /// For KVO callbacks, which aren't marked as running on the main actor.
    private nonisolated static func changed() {
        DispatchQueue.main.async { RepoTabs.shared.setNeedsUpdate() }
    }

    private func forget(_ id: ObjectIdentifier) {
        tracked[id] = nil
        labels[id] = nil
        windowObservers[id] = nil
        groupOf[id] = nil
        placedIn[id] = nil
    }

    private func update() {
        tracked = tracked.filter { $0.value.window != nil }
        let windows = tracked.values.compactMap(\.window)
        var groups: [ObjectIdentifier: NSWindowTabGroup] = [:]
        for window in windows {
            if let group = window.tabGroup { groups[ObjectIdentifier(group)] = group }
        }
        for (id, group) in groups where groupObservers[id] == nil {
            groupObservers[id] = [
                group.observe(\.windows) { _, _ in Self.changed() },
                group.observe(\.selectedWindow) { _, _ in Self.changed() },
                group.observe(\.isTabBarVisible) { _, _ in Self.changed() },
            ]
        }
        groupObservers = groupObservers.filter { groups[$0.key] != nil }
        for window in windows { Self.hideNativeTabBar(in: window) }
        updateTabGroups(windows)
        version &+= 1
    }

    // MARK: - Tab groups

    func groupID(of window: NSWindow) -> String? { groupOf[ObjectIdentifier(window)] }
    func group(of window: NSWindow) -> TabGroup? { groupID(of: window).flatMap { groups[$0] } }

    /// Add Tab to New Group: a group of just this tab, with its editor open to name it.
    func addToNewGroup(_ window: NSWindow) {
        let group = TabGroup(id: UUID().uuidString, color: TabGroups.nextColor(used: groups.values.map(\.color)))
        groups[group.id] = group
        groupOf[ObjectIdentifier(window)] = group.id
        groupsChanged()
        // Once its label is in the strip, to show the editor under it.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [self] in
            if groups[group.id] != nil { editing = group.id }
        }
    }

    /// Remove from Group: the tab moves past the group's last tab, so the group stays in one piece.
    func removeFromGroup(_ window: NSWindow) {
        let row = window.tabbedWindows ?? [window]
        let index = row.firstIndex(of: window) ?? 0
        let to = TabGroups.indexLeavingGroup(index, in: row.map { groupOf[ObjectIdentifier($0)] })
        groupOf[ObjectIdentifier(window)] = nil
        if to != index { move(window, to: to) }
        groupsChanged()
    }

    /// A dragged tab let go: at `index` of its row, in `group` (nil: none).
    func drop(_ window: NSWindow, at index: Int, in group: String?) {
        groupOf[ObjectIdentifier(window)] = group
        move(window, to: index)
        groupsChanged()
    }

    func rename(_ id: String, to title: String) {
        guard groups[id] != nil, groups[id]?.title != title else { return }
        groups[id]?.title = title
        groupsChanged()
    }

    func recolor(_ id: String, to color: TabGroupColor) {
        guard groups[id] != nil else { return }
        groups[id]?.color = color
        groupsChanged()
    }

    /// Ungroup: the tabs stay where they are, in no group.
    func ungroup(_ id: String) {
        groupOf = groupOf.filter { $0.value != id }
        groups[id] = nil
        if editing == id { editing = nil }
        groupsChanged()
    }

    /// Close Group: closes the group's tabs.
    func closeGroup(_ id: String) {
        if editing == id { editing = nil }
        let windows = tracked.values.compactMap(\.window).filter { groupOf[ObjectIdentifier($0)] == id }
        for window in windows { window.performClose(nil) }
    }

    /// The groups saved with the last session's tabs (`tabs`, all of them),
    /// for the tabs reopening now.
    func restoreGroups(_ saved: [SavedTabGroup], tabs: [TabTarget]) {
        let restored = TabGroups.restored(saved)
        groups.merge(restored.groups) { current, _ in current }
        restoring = (Set(tabs), restored.members)
    }

    /// The last session's tabs are all open: from now on tabs join groups as usual.
    func finishRestoringGroups() {
        guard restoring != nil else { return }
        update()
        restoring = nil
        update()
    }

    private func groupsChanged() {
        setNeedsUpdate()
        OpenSession.save()
    }

    /// Gives new tabs their group, keeps every group in one piece and in one
    /// window, and forgets groups without tabs.
    private func updateTabGroups(_ windows: [NSWindow]) {
        var rows: [(id: ObjectIdentifier, windows: [NSWindow])] = []
        for window in windows {
            let id = window.tabGroup.map(ObjectIdentifier.init) ?? ObjectIdentifier(window)
            guard !rows.contains(where: { $0.id == id }) else { continue }
            rows.append((id, (window.tabGroup?.windows ?? [window]).filter { tracked[ObjectIdentifier($0)] != nil }))
        }
        var changed = false
        var inOtherRows = Set<String>()
        for row in rows {
            var ids = row.windows.map { groupOf[ObjectIdentifier($0)] }
            for (i, window) in row.windows.enumerated() {
                let id = ObjectIdentifier(window)
                if let restoring, let target = OpenSession.target(of: window), restoring.tabs.contains(target) {
                    ids[i] = restoring.groups[target]
                } else if placedIn[id] != row.id {
                    ids[i] = TabGroups.groupForNewTab(at: i, in: ids)
                }
                placedIn[id] = row.id
            }
            // A tab moved to another window leaves its group there.
            ids = TabGroups.contiguous(ids.map { $0.flatMap { inOtherRows.contains($0) ? nil : $0 } })
            for (window, group) in zip(row.windows, ids) where groupOf[ObjectIdentifier(window)] != group {
                groupOf[ObjectIdentifier(window)] = group
                changed = true
            }
            inOtherRows.formUnion(ids.compactMap { $0 })
        }
        guard restoring == nil else { return }
        let used = Set(groupOf.values)
        groups = groups.filter { used.contains($0.key) }
        if let editing, !used.contains(editing) { self.editing = nil }
        if changed { OpenSession.save() }
    }

    /// AppKit shows its tab bar as soon as a group has a second tab, and
    /// `toggleTabBar` can't hide it then. It is a titlebar accessory, so hide
    /// that accessory instead.
    private static func hideNativeTabBar(in window: NSWindow) {
        for accessory in window.titlebarAccessoryViewControllers
        where !accessory.isHidden && !(accessory.view is NSHostingView<RepoTabStrip>) && containsTabBar(accessory.view) {
            accessory.isHidden = true
        }
    }

    private static func containsTabBar(_ view: NSView) -> Bool {
        String(describing: type(of: view)).contains("TabBar") || view.subviews.contains { containsTabBar($0) }
    }

    /// The full-width view that holds the traffic lights.
    private static func titlebarView(of button: NSView, in window: NSWindow) -> NSView? {
        var view = button.superview
        while let v = view, v.frame.width < window.frame.width - 1 { view = v.superview }
        return view
    }
}

/// The strip sits in the title bar, where a drag moves the window by default.
/// Tabs are dragged to reorder them instead; the empty space still moves the
/// window (`WindowDragArea`). Like the traffic lights, a tab reacts to the
/// first click even while the window is in the background.
private final class TabStripHostingView: NSHostingView<RepoTabStrip> {
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Weak window reference that SwiftUI can hold in a view value.
struct WindowRef {
    weak var window: NSWindow?
    init(_ window: NSWindow) { self.window = window }
}

/// The tab row: one tab per open worktree, × on the selected or hovered tab,
/// middle-click closes, "+" opens a new tab, drag a tab sideways to move it,
/// into a group or out of one. A group's label comes before its tabs.
/// Empty space drags the window.
struct RepoTabStrip: View {
    static let height: CGFloat = 26
    static let tabHeight: CGFloat = 24
    private static let space = "repoTabStrip"

    let window: WindowRef
    private var tabs: RepoTabs { RepoTabs.shared }
    @State private var drag: Drag?
    @State private var tabWidth: CGFloat = 0
    @State private var labelWidths: [String: CGFloat] = [:]

    /// A tab being dragged: it follows the pointer, the others step aside, and
    /// it moves in the tab group when let go, in the group it hovers in.
    private struct Drag {
        let id: ObjectIdentifier
        let from: Int
        /// Pointer x minus the tab's leading edge when the drag started.
        let grab: CGFloat
        /// Each tab's leading x when the drag started.
        let slots: [Double]
        var x: CGFloat
        var to: Int
        /// The group it lands in if let go now.
        var group: String?
    }

    private var stride: CGFloat { tabWidth + TabRowLayout.spacing }

    /// One tab's content, read in `body` so a change redraws the strip.
    private struct Item: Identifiable {
        let window: NSWindow
        let name: String
        let detail: String?
        let symbol: String
        let selected: Bool
        let group: TabGroup?
        var id: ObjectIdentifier { ObjectIdentifier(window) }
    }

    /// What the row shows: tabs, and a label before each group's first tab.
    private enum Entry: Identifiable {
        case label(TabGroup, first: Int)
        case tab(Int, Item)

        var id: AnyHashable {
            switch self {
            case .label(let group, _): "group " + group.id
            case .tab(_, let item): item.id
            }
        }
    }

    var body: some View {
        let _ = tabs.version
        let _ = tabs.editing
        let windows = window.window.map { $0.tabbedWindows ?? [$0] } ?? []
        let selected = window.window?.tabGroup?.selectedWindow ?? window.window
        let items = windows.map { w in
            let label = tabs.label(for: w)
            return Item(window: w, name: label?.tabName ?? (w.title.isEmpty ? L("New Tab") : w.title),
                        detail: label?.tabDetail, symbol: label?.symbol ?? "plus.square.dashed", selected: w === selected,
                        group: tabs.group(of: w))
        }
        let row = items.map { $0.group?.id }
        let layout = TabGroups.items(row)
        let entries: [Entry] = layout.indices.compactMap { k in
            switch layout[k] {
            case .label:
                // A label always comes right before its group's first tab.
                guard case .tab(let first) = layout[k + 1], let group = items[first].group else { return nil }
                return .label(group, first: first)
            case .tab(let i):
                return .tab(i, items[i])
            }
        }
        TabRowLayout(row: row) {
            ForEach(entries) { entry in
                switch entry {
                case .label(let group, let first):
                    TabGroupLabel(group: group, editing: editingBinding(group.id))
                        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { labelWidths[group.id] = $0 }
                        .offset(x: labelOffset(first: first, row: row))
                        .animation(drag?.from == first ? nil : .snappy(duration: 0.2), value: drag?.to)
                case .tab(let index, let item):
                    tab(item, index: index, items: items, row: row)
                }
            }
            Button { WindowChrome.newTab(nextTo: window.window) } label: {
                Image(systemName: "plus")
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: Self.tabHeight, height: Self.tabHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(HoverFillStyle(hover: 0.08, pressed: 0.16, radius: Theme.Radius.control))
            .help(Text("New Tab"))
            WindowDragArea()
        }
        .coordinateSpace(.named(Self.space))
        .frame(height: Self.height)
    }

    private func tab(_ item: Item, index: Int, items: [Item], row: [String?]) -> some View {
        let w = item.window
        let dragged = drag?.id == item.id
        // While dragged, the tab shows the group it would land in.
        let group = dragged ? drag?.group.flatMap { tabs.groups[$0] } : item.group
        return RepoTab(title: (item.name, item.detail), symbol: item.symbol, selected: item.selected,
                       groupColor: group.map { Theme.tabGroup($0.color) }, inGroup: item.group != nil,
                       canCloseOthers: items.count > 1,
                       select: { select(w) }, close: { w.performClose(nil) },
                       closeOthers: { closeOthers(than: w, in: items.map(\.window)) },
                       newTabToTheRight: {
                           // In front first: a new tab only joins a window that is on screen.
                           select(w)
                           WindowChrome.newTab(nextTo: w)
                       },
                       toggleGroup: { item.group == nil ? tabs.addToNewGroup(w) : tabs.removeFromGroup(w) })
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { tabWidth = $0 }
            .offset(x: offset(of: index))
            .animation(dragged ? nil : .snappy(duration: 0.2), value: drag?.to)
            .zIndex(dragged ? 1 : 0)
            .shadow(color: .black.opacity(dragged ? 0.18 : 0), radius: 4, y: 1)
            .gesture(DragGesture(minimumDistance: 4, coordinateSpace: .named(Self.space))
                .onChanged { dragChanged($0, id: item.id, index: index, row: row) }
                .onEnded { _ in dragEnded(items.map(\.window), row: row) })
    }

    private func editingBinding(_ id: String) -> Binding<Bool> {
        // Only the tab in front shows the editor: the others' strips are hidden with their windows.
        let front = window.window.map { w in w.tabGroup?.selectedWindow.map { $0 === w } ?? true } ?? false
        return Binding(get: { front && tabs.editing == id },
                       set: { show in
                           if show { tabs.editing = id } else if tabs.editing == id { tabs.editing = nil }
                       })
    }

    private func offset(of index: Int) -> CGFloat {
        guard let drag else { return 0 }
        if index == drag.from { return draggedOffset(drag) }
        return CGFloat(TabReorder.shift(of: index, from: drag.from, to: drag.to)) * stride
    }

    /// A label steps aside with its group's first tab; it goes along with a
    /// dragged tab that is its group's only one.
    private func labelOffset(first: Int, row: [String?]) -> CGFloat {
        guard let drag else { return 0 }
        if first == drag.from, row.filter({ $0 == row[first] }).count == 1 { return draggedOffset(drag) }
        return CGFloat(TabGroups.labelShift(first: first, from: drag.from, to: drag.to)) * stride
    }

    /// How far the dragged tab is from its slot: it follows the pointer, kept inside the row.
    private func draggedOffset(_ drag: Drag) -> CGFloat {
        let edge = min(max(0, drag.x - drag.grab), CGFloat(drag.slots.last ?? 0))
        return edge - CGFloat(drag.slots[drag.from])
    }

    private func dragChanged(_ value: DragGesture.Value, id: ObjectIdentifier, index: Int, row: [String?]) {
        if drag?.id != id {
            let slots = TabGroups.slots(row, tabWidth: Double(tabWidth), spacing: Double(TabRowLayout.spacing),
                                        labelWidth: { Double(labelWidths[$0] ?? 0) })
            guard slots.indices.contains(index) else { return }
            drag = Drag(id: id, from: index, grab: value.startLocation.x - CGFloat(slots[index]), slots: slots,
                        x: value.location.x, to: index, group: row[index])
        }
        guard var current = drag else { return }
        current.x = value.location.x
        let drop = TabGroups.drop(row: row, from: current.from, leadingEdge: Double(current.x - current.grab),
                                  slots: current.slots, buffer: Double(tabWidth / 4))
        current.to = drop.to
        current.group = drop.group
        drag = current
    }

    private func dragEnded(_ windows: [NSWindow], row: [String?]) {
        guard let done = drag else { return }
        // Moved and redrawn in one go, so the tabs don't jump back for a frame.
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            if windows.indices.contains(done.from), done.to != done.from || done.group != row[done.from] {
                tabs.drop(windows[done.from], at: done.to, in: done.group)
            }
            drag = nil
        }
    }

    private func select(_ w: NSWindow) {
        if let group = w.tabGroup, group.selectedWindow !== w { group.selectedWindow = w }
        w.makeKeyAndOrderFront(nil)
    }

    private func closeOthers(than keep: NSWindow, in windows: [NSWindow]) {
        for w in windows where w !== keep { w.performClose(nil) }
    }
}

private struct RepoTab: View {
    let title: (name: String, detail: String?)
    let symbol: String
    let selected: Bool
    /// The color of the tab's group, if it is in one.
    let groupColor: Color?
    let inGroup: Bool
    let canCloseOthers: Bool
    let select: () -> Void
    let close: () -> Void
    let closeOthers: () -> Void
    let newTabToTheRight: () -> Void
    /// Add Tab to New Group, or Remove from Group for a tab in one.
    let toggleGroup: () -> Void
    @State private var hovering = false

    private enum Style {
        static let fill = 0.04
        static let hoverFill = 0.07
        static let selectedFill = 0.11
        /// A grouped tab is tinted with its group's color.
        static let groupFill = 0.14
        static let groupHoverFill = 0.20
        static let groupSelectedFill = 0.26
        static let groupLine: CGFloat = 2
        static let closeGlyph = Font.system(size: 9, weight: .bold)
    }

    private var fill: Color {
        if let groupColor {
            return groupColor.opacity(selected ? Style.groupSelectedFill : hovering ? Style.groupHoverFill : Style.groupFill)
        }
        return Color.primary.opacity(selected ? Style.selectedFill : hovering ? Style.hoverFill : Style.fill)
    }

    var body: some View {
        HStack(spacing: Theme.Space.s) {
            Image(systemName: symbol)
                .font(Theme.Font.small)
                .foregroundStyle(selected ? Color.accentColor : .secondary)
                .frame(width: Theme.Metrics.iconWidth)
            HStack(spacing: Theme.Space.s) {
                // The repository name gets the room first; the worktree folder is cut before it.
                Text(verbatim: title.name)
                    .font(selected ? Theme.Font.headline : Theme.Font.body)
                    .foregroundStyle(selected ? .primary : .secondary)
                    .layoutPriority(1)
                if let detail = title.detail {
                    Text(verbatim: detail)
                        .font(Theme.Font.small)
                        .foregroundStyle(.tertiary)
                        .truncationMode(.tail)
                }
            }
            .lineLimit(1)
            .truncationMode(.middle)
            Spacer(minLength: 0)
            Button(action: close) {
                Image(systemName: "xmark")
                    .font(Style.closeGlyph)
                    .frame(width: Theme.Metrics.iconWidth, height: Theme.Metrics.iconWidth)
                    .contentShape(Rectangle())
            }
            .buttonStyle(HoverFillStyle(hover: 0.10, pressed: 0.20, radius: Theme.Radius.badge))
            .foregroundStyle(.secondary)
            .opacity(selected || hovering ? 1 : 0)
            .help(Text("Close Tab"))
        }
        .padding(.leading, Theme.Space.m)
        .padding(.trailing, Theme.Space.s)
        .frame(height: RepoTabStrip.tabHeight)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.control).fill(fill))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.control)
                .strokeBorder(selected ? groupColor?.opacity(0.6) ?? Theme.cardBorder : .clear, lineWidth: Theme.Metrics.hairline))
        // The group's color along the bottom edge, as under a Chrome tab group.
        .overlay(alignment: .bottom) {
            if let groupColor {
                Capsule().fill(groupColor)
                    .frame(height: Style.groupLine)
                    .padding(.horizontal, Theme.Radius.control)
            }
        }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(perform: select)
        .overlay(MiddleClick(action: close))
        .help(Text(verbatim: [title.name, title.detail].compactMap { $0 }.joined(separator: " · ")))
        .contextMenu {
            Button("New Tab to the Right", action: newTabToTheRight)
            Button(inGroup ? "Remove from Group" : "Add Tab to New Group", action: toggleGroup)
            Divider()
            Button("Close Tab", action: close)
            Button("Close Other Tabs", action: closeOthers).disabled(!canCloseOthers)
        }
    }
}

/// A group's label before its first tab: its name on its color, or just the
/// color while it has no name. A click opens the group's editor.
private struct TabGroupLabel: View {
    let group: TabGroup
    @Binding var editing: Bool

    static let height: CGFloat = 20
    private static let maxWidth: CGFloat = 140
    private static let dot: CGFloat = 10

    var body: some View {
        Button { editing = true } label: {
            Group {
                if group.title.isEmpty {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Theme.tabGroup(group.color))
                        .frame(width: Self.dot, height: Self.dot)
                        .frame(width: Self.height, height: Self.height)
                } else {
                    Text(verbatim: group.title)
                        .font(Theme.Font.caption)
                        .foregroundStyle(Theme.tabGroupText(group.color))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.horizontal, Theme.Space.m)
                        .frame(height: Self.height)
                        .background(RoundedRectangle(cornerRadius: Theme.Radius.control).fill(Theme.tabGroup(group.color)))
                }
            }
            .frame(maxWidth: Self.maxWidth)
            .contentShape(Rectangle())
        }
        .buttonStyle(HoverFillStyle(hover: group.title.isEmpty ? 0.08 : 0, pressed: 0.16, radius: Theme.Radius.control))
        .help(group.title.isEmpty ? Text("Edit Group") : Text(verbatim: group.title))
        .popover(isPresented: $editing, arrowEdge: .bottom) {
            TabGroupEditor(group: group)
        }
    }
}

/// Name, color, Ungroup and Close Group, under a group's label.
private struct TabGroupEditor: View {
    let group: TabGroup
    @State private var title: String
    @FocusState private var focused: Bool
    private var tabs: RepoTabs { RepoTabs.shared }

    init(group: TabGroup) {
        self.group = group
        _title = State(initialValue: group.title)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            TextField("Name this group", text: $title)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onChange(of: title) { _, new in tabs.rename(group.id, to: new) }
                .onSubmit { tabs.editing = nil }
            HStack(spacing: Theme.Space.s) {
                ForEach(TabGroupColor.allCases, id: \.self) { color in
                    Button { tabs.recolor(group.id, to: color) } label: {
                        Circle()
                            .fill(Theme.tabGroup(color))
                            .frame(width: 18, height: 18)
                            .overlay {
                                if tabs.groups[group.id]?.color == color {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundStyle(Theme.tabGroupText(color))
                                }
                            }
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help(Text(verbatim: color.title))
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                row("Ungroup") { tabs.ungroup(group.id) }
                row("Close Group") { tabs.closeGroup(group.id) }
            }
        }
        .padding(Theme.Space.l)
        .frame(width: 236)
        .onAppear { focused = true }
    }

    private func row(_ title: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(HoverFillStyle.chrome())
    }
}

extension TabGroupColor {
    /// For the color buttons' help.
    var title: String {
        switch self {
        case .grey: L("Grey")
        case .blue: L("Blue")
        case .red: L("Red")
        case .yellow: L("Yellow")
        case .green: L("Green")
        case .pink: L("Pink")
        case .purple: L("Purple")
        case .cyan: L("Cyan")
        case .orange: L("Orange")
        }
    }
}

/// Catches only middle clicks; every other event passes through to the tab.
private struct MiddleClick: NSViewRepresentable {
    let action: () -> Void

    func makeNSView(context: Context) -> CatcherView { CatcherView() }
    func updateNSView(_ view: CatcherView, context: Context) { view.action = action }

    final class CatcherView: NSView {
        var action: () -> Void = {}

        override func hitTest(_ point: NSPoint) -> NSView? {
            switch NSApp.currentEvent?.type {
            case .otherMouseDown, .otherMouseUp, .otherMouseDragged: super.hitTest(point)
            default: nil
            }
        }

        override func otherMouseUp(with event: NSEvent) {
            if event.buttonNumber == 2 { action() } else { super.otherMouseUp(with: event) }
        }
    }
}

/// Empty strip space moves the window, and a double-click does what the
/// system setting says for title bars (zoom by default).
private struct WindowDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> DragView { DragView() }
    func updateNSView(_ view: DragView, context: Context) {}

    final class DragView: NSView {
        override var mouseDownCanMoveWindow: Bool { true }

        override func mouseDown(with event: NSEvent) {
            guard let window else { return }
            if event.clickCount == 2 {
                switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
                case "Minimize": window.performMiniaturize(nil)
                case "None": break
                default: window.performZoom(nil)
                }
            } else {
                window.performDrag(with: event)
            }
        }
    }
}

/// Tells the window's tab what to show. Used by the repo view.
struct RepoTabLabelReporter: NSViewRepresentable {
    let label: RepoTabLabel

    func makeNSView(context: Context) -> ReporterView { ReporterView() }
    func updateNSView(_ view: ReporterView, context: Context) { view.label = label }

    final class ReporterView: NSView {
        var label: RepoTabLabel? { didSet { report() } }
        private weak var reported: NSWindow?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil, let reported { RepoTabs.shared.clearLabel(label, for: reported) }
            report()
        }

        private func report() {
            guard let window, let label else { return }
            reported = window
            RepoTabs.shared.setLabel(label, for: window)
        }
    }
}

/// Lays out the strip: the tabs at equal widths like GitKraken's (they shrink
/// when there are many), each group's label before its first tab, then "+",
/// then the rest as window drag space. The subviews are the labels and tabs
/// in `TabGroups.items(row)` order, then "+" and the drag area.
private struct TabRowLayout: Layout {
    /// The group of each tab.
    let row: [String?]

    private static let tabMinWidth: CGFloat = 72
    private static let tabMaxWidth: CGFloat = 220
    static let spacing = Theme.Space.xs
    /// Kept free after "+" so the window can always be dragged by the strip.
    private static let dragMinWidth: CGFloat = 40

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: proposal.width ?? Self.tabMaxWidth, height: proposal.height ?? RepoTabStrip.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let items = TabGroups.items(row)
        guard subviews.count == items.count + 2 else { return }
        var labelWidths: [String: CGFloat] = [:]
        for (item, view) in zip(items, subviews) {
            if case .label(let group) = item { labelWidths[group] = view.sizeThatFits(.unspecified).width }
        }
        let plus = subviews[items.count]
        let plusWidth = plus.sizeThatFits(.unspecified).width
        let free = bounds.width - plusWidth - Self.dragMinWidth - labelWidths.values.reduce(0, +)
            - Self.spacing * CGFloat(items.count + 1)
        let tabWidth = row.isEmpty ? 0 : min(Self.tabMaxWidth, max(Self.tabMinWidth, free / CGFloat(row.count)))
        let xs = TabGroups.positions(row, tabWidth: Double(tabWidth), spacing: Double(Self.spacing),
                                     labelWidth: { Double(labelWidths[$0] ?? 0) })
        for (item, (view, x)) in zip(items, zip(subviews, xs)) {
            let width: CGFloat
            let height: CGFloat
            switch item {
            case .label(let group): (width, height) = (labelWidths[group] ?? 0, TabGroupLabel.height)
            case .tab: (width, height) = (tabWidth, RepoTabStrip.tabHeight)
            }
            view.place(at: CGPoint(x: bounds.minX + CGFloat(x), y: bounds.midY), anchor: .leading,
                       proposal: ProposedViewSize(width: width, height: height))
        }
        var x = bounds.minX + CGFloat(xs.last.map { $0 } ?? 0) + (row.isEmpty ? 0 : tabWidth + Self.spacing)
        plus.place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading, proposal: .unspecified)
        x += plusWidth + Self.spacing
        subviews[items.count + 1].place(at: CGPoint(x: x, y: bounds.minY), anchor: .topLeading,
                                        proposal: ProposedViewSize(width: max(0, bounds.maxX - x), height: bounds.height))
    }
}
