import GitCoworkCore
import SwiftUI

/// The main window for one worktree: sidebar | center | inspector.
///
/// This body only does layout. Each column is its own view that reads just
/// the model values it needs, so typing a commit message or selecting a
/// commit doesn't re-render the sidebar or the toolbar.
struct RepoView: View {
    @Bindable var model: RepoModel
    let openHere: (String) -> Void
    let openInNewTab: (String) -> Void

    @AppStorage(Prefs.Key.sidebarVisible) private var sidebarVisible = true
    @Environment(\.toggleWorkspace) private var toggleWorkspace
    @Environment(\.workspaceName) private var workspaceName
    @AppStorage(Prefs.Key.sidebarWidth) private var sidebarWidth = Double(Layout.sidebarIdeal)
    @AppStorage(Prefs.Key.inspectorWidth) private var inspectorWidth = Double(Layout.inspectorIdeal)

    var body: some View {
        // A plain row of panels (not NavigationSplitView): the toolbar and the
        // tab bar then span the whole window, and all three panel headers start
        // on the same line, like GitKraken. Not an HSplitView either: it lays
        // out at its own widths first and only then takes saved ones, so the
        // panels jumped whenever a repository opened. Sidebar and inspector
        // have the widths they are dragged to; the center takes the rest.
        VStack(spacing: 0) {
            GeometryReader { geo in
                let fit = fitted(total: geo.size.width)
                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        if sidebarVisible {
                            SidebarColumn(model: model, openHere: openHere, openInNewTab: openInNewTab)
                                .equatable()
                                .frame(width: fit.sidebar)
                                .frame(maxHeight: .infinity)
                                // Not under the tab bar: only the panel itself is tinted.
                                .background(Theme.sidebarBackground, ignoresSafeAreaEdges: [])
                            ResizeDivider(width: $sidebarWidth, range: fit.sidebarRange)
                        }
                        CenterColumn(model: model, openHere: openHere, openInNewTab: openInNewTab)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        ResizeDivider(width: $inspectorWidth, range: fit.inspectorRange, panelOnLeft: false)
                        InspectorColumn(model: model, openHere: openHere, openInNewTab: openInNewTab)
                            .frame(width: fit.inspector)
                            .frame(maxHeight: .infinity)
                    }
                    // In here: how tall the log may get depends on the room the
                    // panels leave it.
                    CommandLogArea(model: model, available: geo.size.height)
                }
            }
            // A GeometryReader has no minimum of its own, so the window could
            // get narrower than the panels' minimums together and squeeze the
            // center. This keeps the window at least that wide.
            .frame(minWidth: minimumWidth)
            Divider()
            StatusBar(model: model)
        }
        .toolbar {
            RepoToolbar(model: model, openHere: openHere, openInNewTab: openInNewTab, toggleWorkspace: toggleWorkspace) {
                withAnimation(.easeOut(duration: 0.15)) { sidebarVisible.toggle() }
            }
        }
        // One search field, for whatever the center shows.
        .searchable(text: searchText, placement: .toolbar, prompt: Text(searchPrompt))
        .navigationTitle(model.tabLabel.inWorkspace(workspaceName).title)
        .modifier(HideToolbarTitle())
        .background(RepoTabLabelReporter(label: model.tabLabel.inWorkspace(workspaceName)))
        .modifier(RepoDialogs(model: model, openInNewTab: openInNewTab))
        .focusedSceneValue(\.repoModel, model)
    }

    private var searchText: Binding<String> {
        switch model.centerMode {
        case .history: $model.filterText
        case .board: $model.taskQuery
        case .reviews: $model.reviewQuery
        }
    }

    private var searchPrompt: String {
        switch model.centerMode {
        case .history: L("Filter commits")
        case .board: L("Search tasks")
        case .reviews: L("Search reviews")
        }
    }

    /// One point for each divider in the row.
    private var dividers: CGFloat { sidebarVisible ? 2 : 1 }

    /// The narrowest row that still gives every panel in it its minimum.
    private var minimumWidth: CGFloat {
        (sidebarVisible ? Layout.sidebarMin : 0) + Layout.centerMin + Layout.inspectorMin + dividers
    }

    /// Panel widths for a row `total` wide: the saved ones, unless the center
    /// would get narrower than its minimum. Then sidebar and inspector give
    /// up room in proportion, down to their own minimums. The ranges are how
    /// far each divider may go now.
    private func fitted(total: CGFloat) -> (sidebar: CGFloat, inspector: CGFloat,
                                            sidebarRange: ClosedRange<Double>, inspectorRange: ClosedRange<Double>) {
        let room = max(0, total - Layout.centerMin - dividers)
        var sidebar = sidebarVisible ? min(max(CGFloat(sidebarWidth), Layout.sidebarMin), Layout.sidebarMax) : 0
        var inspector = min(max(CGFloat(inspectorWidth), Layout.inspectorMin), Layout.inspectorMax)
        let excess = sidebar + inspector - room
        let give = (sidebarVisible ? sidebar - Layout.sidebarMin : 0) + (inspector - Layout.inspectorMin)
        if excess > 0, give > 0 {
            let share = min(1, excess / give)
            if sidebarVisible { sidebar -= (sidebar - Layout.sidebarMin) * share }
            inspector -= (inspector - Layout.inspectorMin) * share
        }
        func range(_ minimum: CGFloat, _ maximum: CGFloat, other: CGFloat) -> ClosedRange<Double> {
            let upper = max(minimum, min(maximum, room - other))
            return Double(minimum)...Double(upper)
        }
        return (sidebar, inspector,
                range(Layout.sidebarMin, Layout.sidebarMax, other: inspector),
                range(Layout.inspectorMin, Layout.inspectorMax, other: sidebar))
    }

    /// Column widths, close to GitKraken's defaults.
    private enum Layout {
        static let sidebarMin: CGFloat = 220
        static let sidebarIdeal: CGFloat = 300
        static let sidebarMax: CGFloat = 440
        static let centerMin: CGFloat = 480
        static let inspectorMin: CGFloat = 320
        static let inspectorIdeal: CGFloat = 440
        static let inspectorMax: CGFloat = 680
    }

}

extension RepoModel {
    /// Window title: "repo", or "repo · folder" for a linked worktree.
    var windowTitle: String {
        tabLabel.worktree.map { "\(name) · \($0)" } ?? name
    }

    /// The tab shows the same, with the folder in a quieter style.
    var tabLabel: RepoTabLabel {
        let isMain = mainWorktreePath == nil || mainWorktreePath == root.path
        return RepoTabLabel(name: name, worktree: isMain ? nil : root.lastPathComponent)
    }
}

/// The sidebar, compared by model identity only: its closures never change
/// meaning for a window, so parent re-renders don't rebuild the sidebar list.
private struct SidebarColumn: View, Equatable {
    let model: RepoModel
    let openHere: (String) -> Void
    let openInNewTab: (String) -> Void

    nonisolated static func == (a: SidebarColumn, b: SidebarColumn) -> Bool { a.model === b.model }

    var body: some View {
        SidebarView(model: model, openHere: openHere, openInNewTab: openInNewTab)
    }
}

/// History graph, task board or review list. An open diff covers whichever
/// is showing; Esc (which clears `openDiff`) returns to it.
private struct CenterColumn: View {
    let model: RepoModel
    let openHere: (String) -> Void
    let openInNewTab: (String) -> Void

    var body: some View {
        let diff = model.openDiff
        let mode = model.centerMode
        ZStack(alignment: .bottom) {
            // Kept alive under a diff so the graph keeps its scroll position.
            if mode == .history {
                HistoryCenter(model: model, openHere: openHere, openInNewTab: openInNewTab)
                    .opacity(diff == nil ? 1 : 0)
                    .allowsHitTesting(diff == nil)
                if diff == nil, model.isLoaded, model.headSHA == nil, model.commits.isEmpty {
                    EmptyRepoState(model: model)
                }
            } else if diff == nil {
                switch mode {
                case .board: BoardView(model: model)
                case .reviews: ReviewsView(model: model)
                case .history: EmptyView()
                }
            }
            if let diff {
                DiffPane(model: model, target: diff)
                    .background(Color(nsColor: .textBackgroundColor))
            }
            UndoHint(model: model)
                .padding(.bottom, Theme.Space.l)
        }
    }
}

/// "Committed · Undo" for a few seconds after an action Edit > Undo can take
/// back, so it's clear that it can (and how). Goes away by itself.
private struct UndoHint: View {
    let model: RepoModel
    @State private var shown: UndoRecord?
    @State private var hide: Task<Void, Never>?

    var body: some View {
        ZStack {
            if let record = shown, model.lastUndo == record {
                HStack(spacing: Theme.Space.m) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.Status.success)
                    Text(verbatim: record.doneText).font(Theme.Font.body.weight(.medium))
                    Button("Undo") {
                        shown = nil
                        Task { await model.undoLastAction() }
                    }
                    .buttonStyle(ActionButtonStyle.secondary())
                    .disabled(model.undoTitle == nil || model.busy != nil)
                    Text(verbatim: "⌘Z").font(Theme.Font.small).foregroundStyle(.tertiary)
                    Button {
                        shown = nil
                    } label: {
                        Image(systemName: "xmark").font(.system(size: 9, weight: .semibold))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Hide")
                }
                .padding(.horizontal, Theme.Space.l)
                .padding(.vertical, Theme.Space.s)
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08)))
                .shadow(color: .black.opacity(0.18), radius: 8, y: 2)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.2), value: shown)
        .onChange(of: model.lastUndo) { _, record in
            hide?.cancel()
            shown = record
            guard record != nil else { return }
            hide = Task {
                try? await Task.sleep(for: .seconds(8))
                if !Task.isCancelled { shown = nil }
            }
        }
    }
}

extension UndoRecord {
    /// What just happened, for the undo hint.
    var doneText: String {
        switch action {
        case .commit: L("Committed")
        case .amend: L("Amended the last commit")
        case .reset: L("Reset the branch")
        case .checkout: L("Switched")
        case .deleteBranch(let name, _, _): String(localized: "Deleted \(name)")
        case .discard: L("Discarded the changes")
        }
    }
}

/// The commit graph. Reads the values that change while typing or selecting,
/// so only this view (and the table it wraps) updates for them.
private struct HistoryCenter: View {
    let model: RepoModel
    let openHere: (String) -> Void
    let openInNewTab: (String) -> Void

    var body: some View {
        let query = CommitQuery(model.filterText)
        ZStack {
            HistoryTable(
                model: model,
                version: model.historyVersion,
                filter: model.filterText,
                searchVersion: model.historySearchVersion,
                wipCount: model.status.changeCount,
                selection: model.selection,
                revealToken: model.revealToken,
                worktreeInfoVersion: model.worktreeInfoVersion,
                draftSummary: model.draftSummary,
                openHere: openHere,
                openInNewTab: openInNewTab)
            if let note = SearchNote(query, in: model) {
                EmptyState(symbol: "magnifyingglass", title: note.title, message: note.message, messageWidth: 420)
                    .background(Color(nsColor: .controlBackgroundColor))
            }
        }
        // `file:` and `change:` ask git; again when the history itself changed.
        .task(id: SearchRun(terms: query.historyKey, history: model.historyVersion)) {
            await model.searchHistory(query)
        }
    }

    private struct SearchRun: Hashable {
        let terms: String?
        let history: Int
    }
}

/// What to say in place of the commit list when a search shows no rows:
/// still looking, or nothing found (and what else to try).
private struct SearchNote {
    let title: String
    let message: String?

    @MainActor
    init?(_ query: CommitQuery, in model: RepoModel) {
        guard !query.isEmpty else { return nil }
        if query.searchesHistory {
            let search = model.historySearch
            let found = search?.commits ?? []
            if found.contains(where: query.matches) { return nil }
            if search?.running ?? true {
                guard found.isEmpty else { return nil }   // the last result is still showing
                title = L("Searching the whole history…")
                message = nil
            } else {
                title = L("No commits found")
                message = Self.nothingFound(query)
            }
        } else {
            guard !model.commits.contains(where: query.matches) else { return nil }
            title = L("No commits match")
            let n = model.commits.count
            let scope = model.hasMoreCommits
                ? String(localized: "Words look at the message, author and SHA of the newest \(n) commits; scroll down in the list to load older ones.")
                : L("Words look at the message, author and SHA of every commit.")
            message = scope + "\n\n" + L("Type file:name to find commits that changed a file, or change:text to find commits that added or removed that text, anywhere in the history.")
        }
    }

    private static func nothingFound(_ query: CommitQuery) -> String {
        switch (query.file, query.change, query.text.isEmpty) {
        case (let file?, nil, true):
            String(localized: "No commit on any branch changed a file with “\(file)” in its path.")
        case (nil, let change?, true):
            String(localized: "No commit on any branch added or removed “\(change)”.")
        default:
            L("No commit on any branch matches every part of the search.")
        }
    }
}

/// Right panel: changes / commit details on History, the selected task or
/// review on Board and Reviews.
private struct InspectorColumn: View {
    let model: RepoModel
    let openHere: (String) -> Void
    let openInNewTab: (String) -> Void

    var body: some View {
        switch model.centerMode {
        case .history:
            switch model.selection {
            case .workingCopy:
                ChangesPanel(model: model)
            case .commit(let sha):
                CommitPanel(model: model, sha: sha)
            case .stash(let sha):
                StashPanel(model: model, sha: sha)
            case .worktree(let path):
                WorktreePanel(model: model, path: path, openHere: openHere, openInNewTab: openInNewTab)
                    .id(path)
            case nil:
                EmptyState(symbol: "point.3.connected.trianglepath.dotted", title: "Select a commit")
            }
        case .board, .reviews:
            switch model.coworkSelection {
            case .task(let id):
                TaskPanel(model: model, taskID: id).id(id)
            case .review(let id):
                ReviewPanel(model: model, reviewID: id).id(id)
            case nil:
                if model.centerMode == .board {
                    EmptyState(symbol: "rectangle.split.3x1", title: "No task selected",
                               message: "Pick a card to see its details and comments.") {
                        ShortcutHint(title: "New task", keys: "⇧⌘T")
                    }
                } else {
                    EmptyState(symbol: "checkmark.bubble", title: "No review selected",
                               message: "Pick a review request to see its changes and comments.")
                }
            }
        }
    }
}

/// Command log drawer above the status bar (⌘J). Its top edge drags to
/// make it taller or shorter, and the height is kept for every window, like
/// the sidebar's width.
private struct CommandLogArea: View {
    let model: RepoModel
    /// Height of the panels and the log together.
    let available: CGFloat
    @AppStorage(Prefs.Key.commandLogHeight) private var savedHeight = CommandLogHeight.ideal

    var body: some View {
        if model.showCommandLog {
            let height = CommandLogHeight.fitted(saved: savedHeight, available: Double(available))
            // A drag starts from the height shown, which is less than the
            // saved one while the window is too short for it.
            ResizeDivider(height: Binding(get: { height }, set: { savedHeight = $0 }),
                          range: CommandLogHeight.range(available: Double(available)))
                // Above the log, so the half of the grip that lies over it takes the drag too.
                .zIndex(1)
            CommandLogView(root: model.root)
                .frame(height: CGFloat(height))
                .clipped()
        }
    }
}

/// Alerts, confirmations and sheets driven by the model.
private struct RepoDialogs: ViewModifier {
    @Bindable var model: RepoModel
    let openInNewTab: (String) -> Void

    func body(content: Content) -> some View {
        content
            .alert(Text(ui: model.alert?.title ?? ""), isPresented: isPresented(\.alert), presenting: model.alert) { _ in
                Button("OK") {}
                Button("Show Command Log") { model.showCommandLog = true }
            } message: { a in
                Text(ui: a.message)
            }
            .alert(Text(ui: model.confirmation?.title ?? ""), isPresented: isPresented(\.confirmation), presenting: model.confirmation) { c in
                Button(L(c.confirmTitle), role: c.destructive ? .destructive : nil) { Task { await c.action() } }
                if let title = c.alternativeTitle, let alternative = c.alternative {
                    Button(title, role: c.destructive ? .destructive : nil) { Task { await alternative() } }
                }
                Button("Cancel", role: .cancel) {}
            } message: { c in
                Text(ui: c.message)
            }
            .sheet(item: $model.problem) { p in
                ProblemSheet(problem: p) { model.showCommandLog = true }
            }
            .sheet(item: $model.sheet) { kind in
                RepoSheet(model: model, kind: kind, openInNewTab: openInNewTab)
            }
    }

    private func isPresented<T>(_ key: ReferenceWritableKeyPath<RepoModel, T?>) -> Binding<Bool> {
        Binding(get: { model[keyPath: key] != nil }, set: { if !$0 { model[keyPath: key] = nil } })
    }
}

/// A repository without any commit (a fresh `git init`, or a clone of an
/// empty one): one button makes the first commit, with a README if needed.
private struct EmptyRepoState: View {
    let model: RepoModel

    var body: some View {
        EmptyState(symbol: "sparkles", title: "No commits yet",
                   message: "Make the first commit to start the history. If there's no README.md yet, git-cowork adds one with the repository's name.",
                   messageWidth: 360) {
            Button("Create Initial Commit") { Task { await model.makeInitialCommit() } }
                .buttonStyle(ActionButtonStyle.primary())
                .disabled(model.busy != nil)
        }
        .background(Color(nsColor: .controlBackgroundColor))
    }
}
