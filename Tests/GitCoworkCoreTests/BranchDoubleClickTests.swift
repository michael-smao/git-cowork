import Testing
@testable import GitCoworkCore

@Suite struct BranchDoubleClickTests {
    private let sha = "abc123"
    private func local(_ name: String, head: Bool = false) -> Ref {
        Ref(fullName: "refs/heads/\(name)", name: name, kind: .localBranch, target: sha, isHead: head)
    }
    private func remote(_ name: String) -> Ref {
        Ref(fullName: "refs/remotes/\(name)", name: name, kind: .remoteBranch, target: sha)
    }

    @Test func remoteOnlyTipPulls() {
        let dev = remote("origin/development")
        #expect(BranchDoubleClick.resolve(refs: [dev]) == .checkoutAndPull(dev))
        #expect(BranchDoubleClick.resolve(refs: [dev], clicked: ["origin/development"]) == .checkoutAndPull(dev))
    }

    @Test func rowPrefersHeadThenLocal() {
        let feature = local("feature"), dev = remote("origin/development")
        #expect(BranchDoubleClick.resolve(refs: [local("feature", head: true), dev]) == .none)
        #expect(BranchDoubleClick.resolve(refs: [feature, dev]) == .checkout(feature))
        #expect(BranchDoubleClick.resolve(refs: [remote("origin/HEAD")]) == .none)
    }

    /// The bug: origin/development's tip also carries the checked-out branch
    /// (say a feature branch that was merged by fast-forward) or another local
    /// branch. Double-clicking "development" in the expanded badge list did
    /// nothing, or checked out the other branch without pulling.
    @Test func clickedRemoteBadgePullsEvenWithLocalBranchesOnTheCommit() {
        let dev = remote("origin/development")
        let clicked = ["origin/development"]
        #expect(BranchDoubleClick.resolve(refs: [local("feature", head: true), dev], clicked: clicked) == .checkoutAndPull(dev))
        #expect(BranchDoubleClick.resolve(refs: [local("feature"), dev], clicked: clicked) == .checkoutAndPull(dev))
    }

    @Test func clickedLocalBadge() {
        let main = local("main"), feature = local("feature")
        let originMain = remote("origin/main")
        #expect(BranchDoubleClick.resolve(refs: [main, feature, originMain], clicked: ["feature"]) == .checkout(feature))
        // Local and remote of the same name share a badge: check out the local one.
        #expect(BranchDoubleClick.resolve(refs: [main, originMain], clicked: ["main", "origin/main"]) == .checkout(main))
        #expect(BranchDoubleClick.resolve(refs: [local("main", head: true), originMain], clicked: ["main", "origin/main"]) == .none)
    }
}
