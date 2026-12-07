import Foundation

/// How a local branch can be deleted from its menu (history and sidebar).
/// Git refuses to delete a branch that any worktree has checked out.
public enum LocalBranchRemoval: Equatable, Sendable {
    /// Checked out in this tab: switch to another branch first.
    case none
    /// Not checked out anywhere: `git branch -D`.
    case delete
    /// Checked out in a linked worktree: remove that worktree (and the branch with it).
    case removeWorktree(Worktree)
    /// Checked out in the main worktree, which can't be removed: it lets go of
    /// the branch (`switch --detach`, same commit, files untouched), then the
    /// branch is deleted.
    case detachMainWorktree(Worktree)

    /// `otherWorktree`: the worktree other than this tab's that has the branch
    /// checked out, if any.
    public static func resolve(isHead: Bool, otherWorktree: Worktree?) -> LocalBranchRemoval {
        guard let wt = otherWorktree else { return isHead ? .none : .delete }
        if !wt.isMain { return .removeWorktree(wt) }
        // A bare main repository has no files and no branch checked out.
        return wt.isBare ? .none : .detachMainWorktree(wt)
    }
}
