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

    /// The bug: development, checked out once in a linked worktree, stayed
    /// there, and checking it out from the main worktree only opened that
    /// worktree again.
    @Test func branchHeldByALinkedWorktreeCanBeTakenBack() {
        #expect(WorktreeCheckout.resolve(branch: "development", here: "/repo", worktrees: [main, linked])
                == .askTakeOrOpen(linked))
        let other = wt("/repo-wt/other", "other")
        #expect(WorktreeCheckout.resolve(branch: "development", here: other.path, worktrees: [main, linked, other])
                == .askTakeOrOpen(linked))
    }

    /// In a linked worktree, picking another branch is how one lands there by
    /// accident: ask whether the main worktree was meant.
    @Test func switchingInALinkedWorktreeAsks() {
        #expect(WorktreeCheckout.resolve(branch: "feature", here: linked.path, worktrees: [main, linked])
                == .askMainOrHere(main: main))
    }

    @Test func branchOfTheMainWorktreeFromALinkedOneGoesThere() {
        #expect(WorktreeCheckout.resolve(branch: "main", here: linked.path, worktrees: [main, linked]) == .openMain(main))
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
    @Test func detachedLinkedWorktreeAsks() {
        let detached = wt("/repo-wt/detached", nil)
        #expect(WorktreeCheckout.resolve(branch: "feature", here: detached.path, worktrees: [main, detached])
                == .askMainOrHere(main: main))
    }
}
