import AppKit
import GitCoworkCore
import SwiftUI

/// Commit history with the branch graph. Backed by NSTableView so it stays
/// smooth with tens of thousands of rows; cells draw themselves directly.
struct HistoryTable: NSViewRepresentable {
    let model: RepoModel
    // Passed in explicitly so SwiftUI calls updateNSView when they change.
    let version: Int
    let filter: String
    /// Changes when a `file:` / `change:` search found other commits.
    let searchVersion: Int
    let wipCount: Int
    let selection: HistorySelection?
    let revealToken: Int
    /// Changes when another worktree's dirty count changes (for its "// WIP" row).
    let worktreeInfoVersion: Int
    /// Shown inside the "// WIP" row, like GitKraken's inline commit summary.
    let draftSummary: String
    /// Switch this window to a worktree, or open it in a new tab (right-click menu).
    let openHere: (String) -> Void
    let openInNewTab: (String) -> Void

    func makeCoordinator() -> HistoryTableCoordinator { HistoryTableCoordinator(model: model) }

    func makeNSView(context: Context) -> NSScrollView {
        let table = HistoryTableView()
        table.style = .plain
        table.rowHeight = GraphStyle.rowHeight
        table.intercellSpacing = .zero
        table.gridStyleMask = []
        table.usesAlternatingRowBackgroundColors = false
        table.allowsColumnReordering = false
        table.allowsMultipleSelection = false
        table.columnAutoresizingStyle = .noColumnAutoresizing   // the message column fills the rest, see fitMessageColumn

        let header = HistoryHeaderView(frame: NSRect(x: 0, y: 0, width: 600, height: GraphStyle.Header.height))
        table.headerView = header

        let hidden = HistoryColumn.hiddenColumns
        for col in HistoryColumn.allCases {
            let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(col.rawValue))
            c.headerCell = HistoryHeaderCell(textCell: col.title)
            c.width = col.width
            c.minWidth = col.minWidth
            c.resizingMask = .userResizingMask
            c.isHidden = hidden.contains(col)
            table.addTableColumn(c)
        }

        let coordinator = context.coordinator
        coordinator.table = table
        coordinator.followColumnDrags()
        table.coordinator = coordinator
        table.dataSource = coordinator
        table.delegate = coordinator
        table.target = coordinator
        table.doubleAction = #selector(HistoryTableCoordinator.doubleClicked)

        let menu = NSMenu()
        menu.delegate = coordinator
        table.menu = menu

        let headerMenu = NSMenu()
        headerMenu.delegate = coordinator.headerMenuDelegate
        header.menu = headerMenu

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(coordinator, selector: #selector(HistoryTableCoordinator.fitMessageColumn),
                                               name: NSView.frameDidChangeNotification, object: scroll.contentView)
        coordinator.badgeHover.attach(to: table, in: scroll)
        sync(context.coordinator)
        return scroll
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        sync(context.coordinator)
    }

    private func sync(_ coordinator: HistoryTableCoordinator) {
        coordinator.openHere = openHere
        coordinator.openInNewTab = openInNewTab
        coordinator.sync(version: version, filter: filter, searchVersion: searchVersion, wipCount: wipCount, selection: selection,
                         revealToken: revealToken, worktreeInfoVersion: worktreeInfoVersion, draftSummary: draftSummary)
    }
}

/// Table subclass for Return on the "// WIP" row.
final class HistoryTableView: NSTableView {
    weak var coordinator: HistoryTableCoordinator?

    override func keyDown(with event: NSEvent) {
        let isReturn = event.keyCode == 36 || event.keyCode == 76
        if isReturn, let coordinator, coordinator.focusSummaryIfWIP(row: selectedRow) { return }
        super.keyDown(with: event)
    }
}

@MainActor
final class HistoryTableCoordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    let model: RepoModel
    weak var table: NSTableView?
    private(set) var rows: [HistoryRow] = []
    /// Drawing info for WIP rows, by row index.
    private(set) var wipInfo: [Int: HistoryWIPInfo] = [:]
    /// Dashed WIP lines that enter a commit row from a lane of their own, by commit index.
    private(set) var wipJoins: [Int: [HistoryWIPJoin]] = [:]
    private(set) var draftSummary = ""

    // History as of the last rebuildRows. `rows` index into these, so cells and
    // actions always see the same commits the table shows, even in the moment
    // between the model loading new history and the next sync.
    private(set) var commits: [Commit] = []
    private(set) var graph: [GraphRow] = []
    private var ancestry: [Bool] = []
    private var commitIndex: [String: Int] = [:]
    var refsByCommit: [String: [Ref]] = [:]
    private(set) var headSHA: String?
    /// HEAD is part of the loaded history. When it isn't (an old branch in a
    /// big repo), nothing is dimmed rather than everything.
    private var headLoaded = false
    /// Lanes the widest row needs, including extra WIP lanes.
    var maxLanes = 1

    private var version = -1
    private var filter = ""
    /// `filter`, read as words and `file:` / `change:` terms.
    private var query = CommitQuery("")
    private var searchVersion = -1
    private var wipCount = -1
    /// Other worktrees' "// WIP" rows as last built (otherWIPRows).
    private var otherWIP: [String]?
    private var revealToken = 0
    /// HEAD the list last scrolled to (scrollToHeadIfMoved).
    private var scrolledToHead: String?
    private var applyingSelection = false
    var fittingColumns = false
    /// The user dragged the graph column; stop auto-sizing it.
    var graphUserResized = false
    /// Watches the column widths while a header drag resizes them (followColumnDrags).
    var columnWidthObservations: [NSKeyValueObservation] = []
    /// rows.count when "load more" was last requested; asks once per history size.
    private var loadMoreRequestedAt = -1
    private let drawCache = HistoryDrawCache()
    /// Branches checked out in linked worktrees, for the badges' worktree icon.
    private var worktreeBranches: Set<String> = []
    lazy var badgeHover = HistoryBadgeHover(coordinator: self)
    private var wipCountsCache: [WIPCount]?
    lazy var headerMenuDelegate = HistoryHeaderMenu(coordinator: self)
    /// From the window, for "Open Worktree" in the right-click menu.
    var openHere: (String) -> Void = { _ in }
    var openInNewTab: (String) -> Void = { _ in }

    // Cowork: tasks and reviews linked to branches, plus pull requests and CI,
    // rebuilt when their stores change (HistoryCoworkMarks.swift).
    var coworkVersion = -1
    var hostVersion = -1
    var tasksByBranch: [String: [CoworkTask]] = [:]
    var reviewByBranch: [String: ReviewRequest] = [:]
    var coworkCache: [Int: HistoryCoworkInfo] = [:]

    /// The list shows matches only, as a flat list without graph lines.
    /// (A term still being typed, like "file:", doesn't filter yet.)
    var isFiltering: Bool { !query.isEmpty }

    init(model: RepoModel) {
        self.model = model
        super.init()
        observeCowork()
    }

    func sync(version: Int, filter: String, searchVersion: Int, wipCount: Int, selection: HistorySelection?, revealToken: Int,
              worktreeInfoVersion: Int, draftSummary: String) {
        guard let table else { return }
        let summaryChanged = draftSummary != self.draftSummary
        self.draftSummary = draftSummary
        refreshCoworkIfNeeded()
        // The rows only change when a "// WIP" row comes or goes, or another
        // worktree's row shows something else. A count that merely changes
        // (every file an agent touches) redraws its row, not the whole table.
        let countsChanged = wipCount != self.wipCount
        let wipRowChanged = (wipCount > 0) != (self.wipCount > 0)
        self.wipCount = wipCount
        let otherWIP = otherWIPRows()
        if version != self.version || filter != self.filter || searchVersion != self.searchVersion
            || wipRowChanged || otherWIP != self.otherWIP {
            let firstLoad = self.version == -1
            self.version = version
            self.filter = filter
            self.query = CommitQuery(filter)
            self.searchVersion = searchVersion
            self.otherWIP = otherWIP
            wipCountsCache = nil
            badgeHover.close()
            rebuildRows()
            table.reloadData()
            sizeGraphColumn()
            if firstLoad {
                applySelection(selection, scroll: true)
                DispatchQueue.main.async { self.fitMessageColumn() }
            }
        } else if summaryChanged, !countsChanged {
            // Typing in the commit summary: only the WIP message changes.
            redrawWIPRow(onlyMessage: true)
        } else {
            // Cheap: the WIP row's counts follow the working copy.
            wipCountsCache = nil
            redrawWIPRow(onlyMessage: false)
        }
        let reveal = revealToken != self.revealToken
        self.revealToken = revealToken
        applySelection(selection, scroll: reveal)
        scrollToHeadIfMoved(selection: selection, revealed: reveal)
    }

    /// Brings the checked-out branch into view when the history first shows
    /// and whenever HEAD moves (checkout, switching worktree), instead of
    /// leaving the list at the newest commit. Waits until HEAD's commit is loaded.
    private func scrollToHeadIfMoved(selection: HistorySelection?, revealed: Bool) {
        guard !isFiltering, let head = headSHA, head != scrolledToHead, let target = headRow() else { return }
        let first = scrolledToHead == nil
        scrolledToHead = head
        // A reveal or a commit picked before the history loaded wins.
        if revealed { return }
        if first, case .commit = selection { return }
        // After this pass, so the table has its new height.
        DispatchQueue.main.async { [weak self] in self?.centerIfHidden(target) }
    }

    /// The working-copy row (it sits right above HEAD), else HEAD's commit.
    private func headRow() -> Int? {
        if let wip = rows.firstIndex(of: .wip) { return wip }
        guard let head = headSHA, let i = commitIndex[head] else { return nil }
        return rows.firstIndex(of: .commit(i))
    }

    private func centerIfHidden(_ row: Int) {
        guard let table, let clip = table.enclosingScrollView?.contentView else { return }
        let rect = table.rect(ofRow: row)
        guard !clip.documentVisibleRect.contains(rect) else { return }
        let maxY = max(0, table.bounds.height - clip.bounds.height)
        let y = min(maxY, max(0, rect.midY - clip.bounds.height / 2))
        table.scroll(NSPoint(x: clip.bounds.minX, y: y))
    }

    /// What the other worktrees' "// WIP" rows show, one entry per row:
    /// everything rebuildRows reads for them.
    private func otherWIPRows() -> [String] {
        model.worktrees.compactMap { wt in
            guard wt.path != model.root.path, !wt.isBare, let head = wt.head,
                  let changes = model.worktreeInfo[wt.path]?.changes, changes > 0 else { return nil }
            return "\(wt.path)\u{1f}\(head)\u{1f}\(wt.branch ?? wt.displayName)\u{1f}\(changes)"
        }
    }

    private func redrawWIPRow(onlyMessage: Bool) {
        guard let table, let r = rows.firstIndex(of: .wip) else { return }
        if onlyMessage {
            let c = table.column(withIdentifier: NSUserInterfaceItemIdentifier(HistoryColumn.message.rawValue))
            if c >= 0 { table.view(atColumn: c, row: r, makeIfNecessary: false)?.needsDisplay = true }
            return
        }
        for c in 0..<table.numberOfColumns {
            table.view(atColumn: c, row: r, makeIfNecessary: false)?.needsDisplay = true
        }
    }

    /// Commit shown in a row, or nil for WIP rows and out-of-range rows.
    func commit(atRow row: Int) -> Commit? {
        guard row >= 0, row < rows.count, case .commit(let i) = rows[row], i < commits.count else { return nil }
        return commits[i]
    }

    // MARK: Rows

    private func rebuildRows() {
        drawCache.resetBadges()
        coworkCache = [:]
        commits = model.commits
        graph = model.graph
        ancestry = model.headAncestry
        commitIndex = model.commitIndex
        refsByCommit = model.refsByCommit
        worktreeBranches = Set(model.worktrees.filter { !$0.isMain && !$0.isBare }.compactMap(\.branch))
        headSHA = model.headSHA
        headLoaded = headSHA.map { commitIndex[$0] != nil } ?? false
        wipJoins = [:]
        maxLanes = graph.lazy.map(\.laneCount).max() ?? 1

        var r: [HistoryRow] = []
        var info: [Int: HistoryWIPInfo] = [:]
        r.reserveCapacity(commits.count + 1)

        if query.searchesHistory { showSearchResults() }
        guard query.isEmpty else {
            for (i, c) in commits.enumerated() where query.matches(c) {
                r.append(.commit(i))
            }
            rows = r
            wipInfo = [:]
            return
        }

        // WIP rows waiting to be placed above a commit index; nil = top of the list.
        var above: [Int?: [(HistoryRow, HistoryWIPInfo)]] = [:]
        // Stashes first, so they sit furthest from their commit, newest on top.
        // One made on a commit that isn't loaded is left out (it's in the sidebar).
        for stash in model.stashes {
            guard let parent = stash.parent, let i = commitIndex[parent] else { continue }
            var w = wipRowInfo(target: i)
            w.stash = stash
            w.branch = stash.branch
            above[i, default: []].append((.stash(stash.sha), w))
        }
        for wt in model.worktrees where wt.path != model.root.path && !wt.isBare {
            guard let changes = model.worktreeInfo[wt.path]?.changes, changes > 0,
                  let head = wt.head, let i = commitIndex[head] else { continue }
            var w = wipRowInfo(target: i)
            w.branch = wt.branch ?? wt.displayName
            w.changes = changes
            above[i, default: []].append((.otherWIP(wt.path), w))
        }
        if wipCount > 0 {
            // Closest to HEAD, below other worktrees sitting on the same commit.
            let target = headSHA.flatMap { commitIndex[$0] }
            above[target, default: []].append((.wip, wipRowInfo(target: target)))
        }

        func place(_ list: [(HistoryRow, HistoryWIPInfo)]?, target: Int?) {
            guard var list else { return }
            // Several WIP rows on one commit: the nearest keeps the commit's lane,
            // the others get free lanes to its right and join the node directly.
            // When the commit's own lane goes on above it (a stash on an older
            // commit), even the nearest moves aside, so that line stays solid.
            guard let target, target < graph.count else {
                for (row, w) in list { info[r.count] = w; r.append(row) }
                return
            }
            let g = graph[target]
            let laneGoesOn = list[0].1.passThrough.contains { $0.lane == g.lane }
            if list.count > 1 || laneGoesOn {
                var taken = Set(list[0].1.passThrough.map(\.lane))
                taken.insert(g.lane)
                var lane = g.lane
                var joins: [HistoryWIPJoin] = []
                for k in stride(from: list.count - (laneGoesOn ? 1 : 2), through: 0, by: -1) {
                    repeat { lane += 1 } while taken.contains(lane)
                    list[k].1.lane = lane
                    let dimmed: Bool = if case .otherWIP = list[k].0 { true } else { false }
                    joins.append(HistoryWIPJoin(lane: lane, color: list[k].1.color, dimmed: dimmed))
                    maxLanes = max(maxLanes, lane + 1)
                }
                wipJoins[target] = joins
                for k in 1..<list.count {
                    list[k].1.dashedThrough = list[..<k].map { ($0.1.lane, $0.1.color) }
                }
            }
            for (row, w) in list {
                info[r.count] = w
                r.append(row)
            }
        }
        place(above[Int?.none], target: nil)
        for i in commits.indices {
            place(above[i], target: i)
            r.append(.commit(i))
        }
        rows = r
        wipInfo = info
    }

    /// A `file:` / `change:` search: the list is what git found in the whole
    /// history instead of the loaded commits. A found commit that is also
    /// loaded keeps its lane color and its dimming.
    private func showSearchResults() {
        let found = model.historySearch?.commits ?? []
        let loaded = commitIndex, loadedGraph = graph, loadedAncestry = ancestry
        var index: [String: Int] = [:]
        index.reserveCapacity(found.count)
        var rowsGraph: [GraphRow] = []
        rowsGraph.reserveCapacity(found.count)
        var onHead: [Bool] = []
        onHead.reserveCapacity(found.count)
        for (i, c) in found.enumerated() {
            index[c.id] = i
            let j = loaded[c.id]
            rowsGraph.append(GraphRow(lane: 0, color: j.flatMap { $0 < loadedGraph.count ? loadedGraph[$0].color : nil } ?? 0))
            onHead.append(j.map { $0 < loadedAncestry.count ? loadedAncestry[$0] : true } ?? true)
        }
        commits = found
        commitIndex = index
        graph = rowsGraph
        ancestry = onHead
        // maxLanes stays that of the loaded graph, so the column keeps its
        // width, as it does while filtering by words.
    }

    private func wipRowInfo(target: Int?) -> HistoryWIPInfo {
        guard let target, target < graph.count else {
            return HistoryWIPInfo(target: target, lane: 0, color: 0, passThrough: [])
        }
        let g = graph[target]
        var seen = Set<Int>()
        let through = g.lines.filter { $0.from == .top }.compactMap { line -> (lane: Int, color: Int)? in
            seen.insert(line.fromLane).inserted ? (line.fromLane, line.color) : nil
        }
        return HistoryWIPInfo(target: target, lane: g.lane, color: g.color, passThrough: through)
    }

    func badges(forCommit i: Int) -> [GraphBadge] {
        if let hit = drawCache.badges(i) { return hit }
        guard i < commits.count else { return [] }
        let refs = refsByCommit[commits[i].id] ?? []
        let b = refs.isEmpty ? [] : GraphBadge.make(refs, remoteNames: model.remotes.map(\.name), worktreeBranches: worktreeBranches)
        drawCache.setBadges(b, for: i)
        return b
    }

    func initials(_ name: String) -> String { drawCache.initials(name) }

    /// Same color as the author's Avatar elsewhere in the app.
    func authorColor(_ email: String) -> NSColor { drawCache.authorColor(email) }

    func wipCounts() -> [WIPCount] {
        if let hit = wipCountsCache { return hit }
        let c = WIPCount.make(model.status)
        wipCountsCache = c
        return c
    }

    /// Lane and color of the node drawn in a row (lane 0 while filtering).
    func node(forRow row: Int) -> (lane: Int, color: Int)? {
        guard row >= 0, row < rows.count else { return nil }
        switch rows[row] {
        case .wip, .otherWIP, .stash:
            guard let w = wipInfo[row] else { return (0, 0) }
            return (w.lane, w.color)
        case .commit(let i):
            guard i < graph.count else { return (0, 0) }
            let g = graph[i]
            return (isFiltering ? 0 : g.lane, g.color)
        }
    }

    func isDimmed(row: Int) -> Bool {
        guard row >= 0, row < rows.count else { return false }
        switch rows[row] {
        case .wip, .stash: return false
        case .otherWIP: return true
        case .commit(let i): return headLoaded && i < ancestry.count && !ancestry[i]
        }
    }

    // MARK: Selection

    private func row(for selection: HistorySelection?) -> Int? {
        switch selection {
        case .workingCopy: return rows.firstIndex(of: .wip)
        case .commit(let sha):
            guard let i = commitIndex[sha] else { return nil }
            return rows.firstIndex(of: .commit(i))
        case .worktree(let path): return rows.firstIndex(of: .otherWIP(path))
        // A stash made on a commit that isn't loaded has no row.
        case .stash(let sha): return rows.firstIndex(of: .stash(sha))
        case nil: return nil
        }
    }

    private func applySelection(_ selection: HistorySelection?, scroll: Bool) {
        guard let table else { return }
        let target = row(for: selection)
        applyingSelection = true
        if let target {
            if table.selectedRow != target {
                table.selectRowIndexes(IndexSet(integer: target), byExtendingSelection: false)
            }
            if scroll { table.scrollRowToVisible(target) }
        } else if table.selectedRow != -1 {
            table.deselectAll(nil)
        }
        applyingSelection = false
    }

    /// Clicking empty space keeps the current selection (the inspector follows the table).
    func tableView(_ tableView: NSTableView, selectionIndexesForProposedSelection proposed: IndexSet) -> IndexSet {
        if proposed.isEmpty && !applyingSelection { return tableView.selectedRowIndexes }
        return proposed
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !applyingSelection, let table else { return }
        let r = table.selectedRow
        guard r >= 0, r < rows.count else { return }
        // Rows map to the commits the table showed when clicked (see `commits`).
        switch rows[r] {
        case .wip: model.selection = .workingCopy
        case .otherWIP(let path):
            if case .worktree = model.openDiff { model.openDiff = nil }   // a file of another worktree
            model.selection = .worktree(path)
        case .stash(let sha):
            model.selection = .stash(sha)
        case .commit:
            if let c = commit(atRow: r) { model.selection = .commit(c.id) }
        }
    }

    /// Returns true when the row is the WIP row and focus moved to the summary field.
    func focusSummaryIfWIP(row: Int) -> Bool {
        guard row >= 0, row < rows.count, rows[row] == .wip else { return false }
        model.selection = .workingCopy
        model.focusSummaryToken += 1
        return true
    }

    @objc func doubleClicked() {
        guard let table else { return }
        doubleClick(row: table.clickedRow)
    }

    /// A click on the badge list hovering over the table: selects its row, and
    /// a double-click acts on the branch badge under the mouse (`badge`), or
    /// does what double-clicking the row does.
    func badgeListClicked(row: Int, event: NSEvent, badge: GraphBadge?) {
        guard let table, row >= 0, row < rows.count else { return }
        table.window?.makeFirstResponder(table)
        if table.selectedRow != row { table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
        if event.clickCount == 2 { doubleClick(row: row, badge: badge) }
    }

    private func doubleClick(row: Int, badge: GraphBadge? = nil) {
        guard row >= 0, row < rows.count else { return }
        if focusSummaryIfWIP(row: row) { return }
        // Another worktree's changes: switch to it, in a tab of its own.
        if case .otherWIP(let path) = rows[row] { openInNewTab(path); return }
        guard let commit = commit(atRow: row) else { return }
        // Double-click a branch tip: check out that branch. A remote-only tip
        // checks out its local branch (or a new tracking one) and pulls. A
        // branch badge in the expanded list acts on that branch alone.
        let clicked = badge.flatMap { $0.kind == .branch ? $0.refNames : nil }
        switch BranchDoubleClick.resolve(refs: refsByCommit[commit.id] ?? [], clicked: clicked) {
        case .none: return
        case .checkout(let local): Task { await model.checkout(local) }
        case .checkoutAndPull(let remote): Task { await model.checkoutAndPull(remote) }
        }
    }

    // MARK: Data source

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let id = NSUserInterfaceItemIdentifier("HistoryRow")
        let view = (tableView.makeView(withIdentifier: id, owner: nil) as? HistoryRowView) ?? {
            let v = HistoryRowView()
            v.identifier = id
            return v
        }()
        view.band = band(forRow: row)
        return view
    }

    func band(forRow row: Int) -> HistoryBand? {
        guard let table, let node = node(forRow: row) else { return nil }
        let graphIndex = table.column(withIdentifier: NSUserInterfaceItemIdentifier(HistoryColumn.graph.rawValue))
        guard graphIndex >= 0 else { return nil }
        let rect = table.rect(ofColumn: graphIndex)
        let x = rect.minX + GraphStyle.nodeX(node.lane, width: rect.width)
        let isCommit: Bool = if case .commit = rows[row] { true } else { false }
        let isHead: Bool = if case .commit(let i) = rows[row], i < commits.count { commits[i].id == headSHA } else { false }
        return HistoryBand(color: Theme.lane(node.color), nodeX: x, dimmed: isDimmed(row: row), showsResting: isCommit, isHead: isHead)
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let id = tableColumn?.identifier, let column = HistoryColumn(rawValue: id.rawValue) else { return nil }
        let cell = (tableView.makeView(withIdentifier: id, owner: nil) as? HistoryCell) ?? {
            let c = HistoryCell()
            c.identifier = id
            return c
        }()
        cell.configure(coordinator: self, column: column, row: row)

        // Near the end: load more history, once per history size.
        if row >= rows.count - 50, loadMoreRequestedAt != rows.count, model.hasMoreCommits, !isFiltering {
            loadMoreRequestedAt = rows.count
            model.loadMoreCommits()
        }
        return cell
    }
}
