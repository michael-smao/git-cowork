import Foundation

/// What double-clicking a commit's branch in the history does.
public enum BranchDoubleClick: Equatable, Sendable {
    /// The checked-out branch, or no branch: nothing to do.
    case none
    /// A local branch: check it out.
    case checkout(Ref)
    /// A remote branch without a local one on this commit: check out its
    /// local branch (a new tracking one if there is none) and pull.
    case checkoutAndPull(Ref)

    /// `refs`: everything on the commit. `clicked`: the ref names of the
    /// badge that was double-clicked (`GraphBadge.refNames`), nil when the
    /// click hit the row elsewhere. A clicked badge counts on its own, so
    /// "development ☁" in the expanded badge list pulls development even
    /// when the checked-out branch or another local branch sits on the same
    /// commit.
    public static func resolve(refs: [Ref], clicked: [String]? = nil) -> BranchDoubleClick {
        let candidates = clicked.map { names in refs.filter { names.contains($0.name) } } ?? refs
        if candidates.contains(where: { $0.kind == .localBranch && $0.isHead }) { return .none }
        if let local = candidates.first(where: { $0.kind == .localBranch }) { return .checkout(local) }
        if let remote = candidates.first(where: { $0.kind == .remoteBranch && !$0.name.hasSuffix("/HEAD") }) {
            return .checkoutAndPull(remote)
        }
        return .none
    }
}
