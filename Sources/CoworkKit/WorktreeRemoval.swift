import Foundation

/// What removing a linked worktree would throw away, looked at right before
/// asking (and again right before removing).
///
/// `git worktree remove` refuses every worktree that holds a submodule, even
/// a clean one ("working trees containing submodules cannot be moved or
/// removed"): the submodule's repository lives in the worktree's own git dir
/// (`.git/worktrees/<name>/modules`) and goes away with it, and git doesn't
/// look inside. Only `--force` gets past that, and `--force` also deletes
/// uncommitted changes and untracked files without a word. So this looks
/// inside, the way git would: a worktree whose files and submodules have
/// nothing to lose can go with `--force`, anything else asks first.
public struct WorktreeRemoval: Equatable, Sendable {
    /// It holds submodules (checked out, or their repositories in its git
    /// dir), so git removes it only with `--force`.
    public var hasSubmodules = false
    /// Uncommitted changes or untracked files, in the worktree or in any of
    /// its submodules. Ignored files (build output) don't count, as for git.
    public var hasChanges = false
    /// Submodules whose repository has commits no remote branch has (a local
    /// branch, a tag, a stash): their only copy goes with the worktree.
    public var commitsOnlyHere: [String] = []

    public init(hasSubmodules: Bool = false, hasChanges: Bool = false, commitsOnlyHere: [String] = []) {
        self.hasSubmodules = hasSubmodules
        self.hasChanges = hasChanges
        self.commitsOnlyHere = commitsOnlyHere
    }

    /// Nothing but ignored files would be lost.
    public var losesNothing: Bool { !hasChanges && commitsOnlyHere.isEmpty }

    /// `worktree remove`. `force` once, never twice: twice would also remove
    /// a locked worktree.
    public static func arguments(path: String, force: Bool) -> [String] {
        ["worktree", "remove"] + (force ? ["--force"] : []) + [path]
    }

    /// Looks at the worktree at `path`. nil when its folder is gone or a
    /// check failed: then nothing is known, and only git's own check (plain
    /// `worktree remove`, no `--force`) may decide.
    public static func check(_ path: String, git: GitExecutor) async -> WorktreeRemoval? {
        let dir = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        let gitDir = await git.git(["rev-parse", "--absolute-git-dir"], in: dir)
        guard gitDir.ok, !gitDir.line.isEmpty else { return nil }
        // Checked-out submodules, nested ones too, as paths below the worktree.
        let listed = await git.git(["submodule", "foreach", "--quiet", "--recursive", #"printf '%s\0' "$displaypath""#], in: dir)
        guard listed.ok else { return nil }
        let submodules = listed.text.split(separator: "\0").map(String.init)
        // Git refuses as soon as this folder exists, even when nothing is
        // checked out any more (after `submodule deinit`, or on a branch
        // without the submodule). Its repositories go with the worktree too.
        let modules = URL(fileURLWithPath: gitDir.line).appendingPathComponent("modules")
        var result = WorktreeRemoval(hasSubmodules: !submodules.isEmpty || FileManager.default.fileExists(atPath: modules.path))

        // The question git itself asks before removing, with untracked files
        // shown whatever status.showUntrackedFiles says. In each submodule
        // too, since `.gitmodules` (ignore = all) can tell status to look away.
        for folder in [dir] + submodules.map({ dir.appendingPathComponent($0) }) {
            let status = await git.git(["status", "--porcelain", "--ignore-submodules=none", "--untracked-files=normal"], in: folder)
            guard status.ok else { return nil }
            if !status.stdout.isEmpty { result.hasChanges = true }
        }

        // Commits that only these repositories have. Status doesn't see a
        // local branch or a stash once HEAD is back on the recorded commit.
        let onlyHere = ["rev-list", "--count", "--all", "--not", "--remotes"]
        var seen = Set<String>()
        for sub in submodules {
            let folder = dir.appendingPathComponent(sub)
            let own = await git.git(["rev-parse", "--absolute-git-dir"], in: folder)
            let count = await git.git(onlyHere, in: folder)
            guard own.ok, count.ok, let n = Int(count.line) else { return nil }
            seen.insert(canonical(own.line))
            if n > 0 { result.commitsOnlyHere.append(sub) }
        }
        for repo in repositories(in: modules) where !seen.contains(canonical(repo.path)) {
            let count = await git.git(["--git-dir=\(repo.path)"] + onlyHere, in: dir)
            guard count.ok, let n = Int(count.line) else { return nil }
            if n > 0 { result.commitsOnlyHere.append(String(repo.path.dropFirst(modules.path.count + 1))) }
        }
        return result
    }

    /// The git repositories below a worktree's `modules` folder. A
    /// submodule's name may hold slashes, and a nested submodule's
    /// repository sits in its parent's own `modules`.
    static func repositories(in dir: URL) -> [URL] {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else { return [] }
        if fm.fileExists(atPath: dir.appendingPathComponent("HEAD").path),
           fm.fileExists(atPath: dir.appendingPathComponent("objects").path) {
            return [dir] + repositories(in: dir.appendingPathComponent("modules"))
        }
        let children = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isSymbolicLinkKey])) ?? []
        return children
            .filter { (try? $0.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true }
            .sorted { $0.path < $1.path }
            .flatMap { repositories(in: $0) }
    }

    private static func canonical(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }
}
