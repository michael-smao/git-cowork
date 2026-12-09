import Testing
@testable import GitCoworkCore

@Suite struct WorktreeCheckoutTests {
    private func wt(_ path: String, _ branch: String?, main: Bool = false, bare: Bool = false) -> Worktree {
        Worktree(path: path, head: "abc", branch: branch, isBare: bare, isLocked: false, isPrunable: false, isMain: main)
    }

    private var main: Worktree { wt("/repo", "main", main: true) }
    private var linked: Worktree { wt("/repo-wt/deeplink", "development") }

    @Test func onlyTheMainWorktree() {
        #expect(WorktreeCheckout.resolve(branch: "dev", here: "/repo", worktrees: [main]) == .here)
        #expect(WorktreeCheckout.resolve(branch: "dev", here: "/repo", worktrees: []) == .here)
    }

    @Test func freeBranchFromTheMainWorktree() {
        #expect(WorktreeCheckout.resolve(branch: "feature", here: "/repo", worktrees: [main, linked]) == .here)
    }

    /// A linked worktree keeps its branch: checking that branch out from
    /// elsewhere opens the worktree, without asking.
    @Test func branchHeldByALinkedWorktreeOpensIt() {
        #expect(WorktreeCheckout.resolve(branch: "development", here: "/repo", worktrees: [main, linked]) == .open(linked))
        let other = wt("/repo-wt/other", "other")
        #expect(WorktreeCheckout.resolve(branch: "development", here: other.path, worktrees: [main, linked, other])
                == .open(linked))
    }

    /// In a linked worktree, another branch goes to the main worktree, so
    /// the linked one stays where it was.
    @Test func switchingInALinkedWorktreeGoesToTheMainOne() {
        #expect(WorktreeCheckout.resolve(branch: "feature", here: linked.path, worktrees: [main, linked]) == .inMain(main))
    }

    @Test func branchOfTheMainWorktreeFromALinkedOneGoesThere() {
        #expect(WorktreeCheckout.resolve(branch: "main", here: linked.path, worktrees: [main, linked]) == .open(main))
    }

    @Test func theBranchAlreadyCheckedOutHere() {
        #expect(WorktreeCheckout.resolve(branch: "development", here: linked.path, worktrees: [main, linked]) == .here)
        #expect(WorktreeCheckout.resolve(branch: "main", here: "/repo", worktrees: [main, linked]) == .here)
    }

    /// A bare main repository has no files to check a branch out in.
    @Test func bareMainRepository() {
        let bare = wt("/repo.git", nil, main: true, bare: true)
        #expect(WorktreeCheckout.resolve(branch: "feature", here: linked.path, worktrees: [bare, linked]) == .here)
    }

    /// A linked worktree on a detached HEAD still is a linked worktree.
    @Test func detachedLinkedWorktreeGoesToTheMainOne() {
        let detached = wt("/repo-wt/detached", nil)
        #expect(WorktreeCheckout.resolve(branch: "feature", here: detached.path, worktrees: [main, detached]) == .inMain(main))
    }
}
