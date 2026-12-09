import Foundation

/// Where checking out a local branch goes when the repository has more than
/// one worktree. Git allows a branch in one worktree at a time. A linked
/// worktree keeps its own branch: checking out a branch never moves one, and
/// never asks. The main worktree is where branches are switched.
public enum WorktreeCheckout: Equatable, Sendable {
    /// Check it out in this worktree.
    case here
    /// Another worktree, the main one or a linked one, has it checked out:
    /// go there. That worktree stays as it is.
    case open(Worktree)
    /// This tab shows a linked worktree and no worktree has the branch: check
    /// it out in the main worktree and go there. This one keeps its branch.
    case inMain(Worktree)

    /// `branch`: the local branch to check out (for a remote branch, the
    /// local branch it would check out). `here`: this tab's worktree path.
    /// `worktrees`: all of the repository's (`git worktree list`).
    public static func resolve(branch: String, here: String, worktrees: [Worktree]) -> WorktreeCheckout {
        let current = worktrees.first { $0.path == here }
        // Already checked out here: nothing to switch.
        if current?.branch == branch { return .here }
        if let holder = worktrees.first(where: { $0.branch == branch && $0.path != here }) {
            return .open(holder)
        }
        guard let current, !current.isMain,
              let main = worktrees.first(where: { $0.isMain && !$0.isBare }) else { return .here }
        return .inMain(main)
    }
}
