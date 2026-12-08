import Foundation

/// Where checking out a local branch goes when the repository has more than
/// one worktree. Git allows a branch in one worktree at a time, so a branch
/// once checked out in a linked worktree stays there: checking it out from
/// the main worktree used to open that worktree every time. A linked worktree
/// is meant for its own branch, so switching branches in one asks first.
public enum WorktreeCheckout: Equatable, Sendable {
    /// Check it out in this worktree.
    case here
    /// The main worktree has it checked out and this tab shows a linked one:
    /// go back to the main worktree (that leaves this one).
    case openMain(Worktree)
    /// A linked worktree has it checked out. Ask: check it out here, and that
    /// worktree lets go of it (`switch --detach`: same commit, files and
    /// changes untouched), or open that worktree.
    case askTakeOrOpen(Worktree)
    /// This tab shows a linked worktree and no worktree has the branch. Ask:
    /// check it out in the main worktree (and go there), or here.
    case askMainOrHere(main: Worktree)

    /// `branch`: the local branch to check out (for a remote branch, the
    /// local branch it would check out). `here`: this tab's worktree path.
    /// `worktrees`: all of the repository's (`git worktree list`).
    public static func resolve(branch: String, here: String, worktrees: [Worktree]) -> WorktreeCheckout {
        let current = worktrees.first { $0.path == here }
        // Already checked out here: nothing to ask.
        if current?.branch == branch { return .here }
        if let holder = worktrees.first(where: { $0.branch == branch && $0.path != here }) {
            // Taking it from the main worktree into a linked one is how a
            // branch gets stuck in a worktree by accident: go there instead.
            return holder.isMain ? .openMain(holder) : .askTakeOrOpen(holder)
        }
        guard let current, !current.isMain,
              let main = worktrees.first(where: { $0.isMain && !$0.isBare }) else { return .here }
        return .askMainOrHere(main: main)
    }
}
