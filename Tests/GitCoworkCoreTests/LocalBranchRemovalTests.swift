import Testing
@testable import GitCoworkCore

@Suite struct LocalBranchRemovalTests {
    private func worktree(main: Bool, bare: Bool = false) -> Worktree {
        Worktree(path: main ? "/repo" : "/repo-feature", head: "abc", branch: "feature",
                 isBare: bare, isLocked: false, isPrunable: false, isMain: main)
    }

    @Test func notCheckedOutAnywhere() {
        #expect(LocalBranchRemoval.resolve(isHead: false, otherWorktree: nil) == .delete)
        #expect(LocalBranchRemoval.resolve(isHead: true, otherWorktree: nil) == .none)
    }

    @Test func linkedWorktreeIsRemoved() {
        let wt = worktree(main: false)
        #expect(LocalBranchRemoval.resolve(isHead: false, otherWorktree: wt) == .removeWorktree(wt))
    }

    /// The bug: a branch checked out in the main worktree, seen from a linked
    /// worktree's tab, had no delete item at all.
    @Test func mainWorktreeLetsGoOfTheBranch() {
        let wt = worktree(main: true)
        #expect(LocalBranchRemoval.resolve(isHead: false, otherWorktree: wt) == .detachMainWorktree(wt))
        #expect(LocalBranchRemoval.resolve(isHead: false, otherWorktree: worktree(main: true, bare: true)) == .none)
    }
}
