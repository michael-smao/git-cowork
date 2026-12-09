import Foundation
import Testing
import CoworkKit

// A throwaway superproject with the submodule `lib` (from a local bare
// remote) and a linked worktree `wt` with that submodule checked out: the
// layout git refuses to remove without --force.

private struct Fixture {
    let dir: URL
    let main: URL
    let wt: URL
    let git = ProcessGit()

    /// `-c` for every call: local submodule URLs need protocol.file, and the
    /// commits here must not ask for a signature.
    static let config = ["-c", "protocol.file.allow=always", "-c", "commit.gpgsign=false", "-c", "tag.gpgsign=false",
                         "-c", "user.name=T", "-c", "user.email=t@example.com"]

    init(submodule: Bool = true) async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("gc-wt-remove-\(UUID().uuidString)")
        main = dir.appendingPathComponent("main")
        wt = dir.appendingPathComponent("wt")
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let lib = dir.appendingPathComponent("lib")
        try await run(["init", "-q", "-b", "main", lib.path], in: dir)
        try write("lib\n", "lib.txt", in: lib)
        try await run(["add", "."], in: lib)
        try await run(["commit", "-qm", "lib"], in: lib)
        try await run(["clone", "-q", "--bare", lib.path, dir.appendingPathComponent("lib.git").path], in: dir)

        try await run(["init", "-q", "-b", "main", main.path], in: dir)
        try write("a\n", "a.txt", in: main)
        try write("target/\n", ".gitignore", in: main)
        try await run(["add", "."], in: main)
        try await run(["commit", "-qm", "one"], in: main)
        if submodule {
            try await run(["submodule", "add", "-q", dir.appendingPathComponent("lib.git").path, "lib"], in: main)
            try await run(["commit", "-qm", "lib"], in: main)
        }
        try await run(["worktree", "add", "-q", "-b", "side", wt.path], in: main)
        if submodule { try await run(["submodule", "update", "--init", "-q"], in: wt) }
    }

    @discardableResult
    func run(_ args: [String], in d: URL) async throws -> String {
        let r = await git.git(Self.config + args, in: d)
        guard r.ok else { throw Failure("git \(args.joined(separator: " ")): \(r.errorText)") }
        return r.line
    }

    func write(_ text: String, _ name: String, in d: URL) throws {
        let file = d.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: file, atomically: true, encoding: .utf8)
    }

    func check() async -> WorktreeRemoval? { await WorktreeRemoval.check(wt.path, git: git) }

    /// Removes `wt` the way the app does, from the main worktree.
    func remove(force: Bool) async -> GitOutput {
        await git.git(WorktreeRemoval.arguments(path: wt.path, force: force), in: main)
    }

    var wtExists: Bool { FileManager.default.fileExists(atPath: wt.path) }

    func cleanUp() { try? FileManager.default.removeItem(at: dir) }

    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ d: String) { description = d }
    }
}

@Suite struct WorktreeRemovalTests {
    @Test func cleanWorktreeWithSubmoduleGoesWithForce() async throws {
        let f = try await Fixture()
        defer { f.cleanUp() }
        // Build output is ignored, in the worktree and in the submodule.
        try f.write("bin\n", "target/app", in: f.wt)
        let lib = f.wt.appendingPathComponent("lib")
        let libGitDir = URL(fileURLWithPath: try await f.run(["rev-parse", "--absolute-git-dir"], in: lib))
        try f.write("target/\n", "info/exclude", in: libGitDir)
        try f.write("bin\n", "target/lib.o", in: lib)

        let plain = await f.remove(force: false)
        #expect(!plain.ok && plain.errorText.contains("submodules cannot be moved or removed"), "the bug: git refuses even a clean one")
        #expect(f.wtExists)

        let check = await f.check()
        #expect(check == WorktreeRemoval(hasSubmodules: true))
        #expect(check?.losesNothing == true)
        #expect(await f.remove(force: true).ok)
        #expect(!f.wtExists)
    }

    @Test func untrackedFileInSubmoduleIsALoss() async throws {
        let f = try await Fixture()
        defer { f.cleanUp() }
        // Even when .gitmodules tells status to look away from the submodule.
        try await f.run(["config", "-f", ".gitmodules", "submodule.lib.ignore", "all"], in: f.wt)
        try await f.run(["commit", "-qam", "ignore lib"], in: f.wt)
        try f.write("draft\n", "notes.txt", in: f.wt.appendingPathComponent("lib"))
        #expect(try await f.run(["status", "--porcelain"], in: f.wt).isEmpty, "plain status sees nothing")

        let check = await f.check()
        #expect(check?.hasSubmodules == true)
        #expect(check?.hasChanges == true)
        #expect(check?.losesNothing == false)
    }

    @Test func changedFileInWorktreeIsALoss() async throws {
        let f = try await Fixture()
        defer { f.cleanUp() }
        try f.write("edited\n", "a.txt", in: f.wt)
        #expect(await f.check() == WorktreeRemoval(hasSubmodules: true, hasChanges: true))
        try await f.run(["checkout", "--", "a.txt"], in: f.wt)
        try f.write("new\n", "new.txt", in: f.wt)
        #expect(await f.check() == WorktreeRemoval(hasSubmodules: true, hasChanges: true))
    }

    @Test func commitOnlyInSubmoduleIsALoss() async throws {
        let f = try await Fixture()
        defer { f.cleanUp() }
        let lib = f.wt.appendingPathComponent("lib")
        try await f.run(["switch", "-q", "-c", "fix"], in: lib)
        try f.write("fixed\n", "lib.txt", in: lib)
        try await f.run(["commit", "-qam", "fix"], in: lib)
        try await f.run(["switch", "-q", "--detach", "origin/main"], in: lib)
        // Back on the recorded commit: status has nothing to say.
        #expect(try await f.run(["status", "--porcelain", "--ignore-submodules=none"], in: f.wt).isEmpty)
        #expect(await f.check() == WorktreeRemoval(hasSubmodules: true, commitsOnlyHere: ["lib"]))
    }

    @Test func stashInSubmoduleIsALoss() async throws {
        let f = try await Fixture()
        defer { f.cleanUp() }
        let lib = f.wt.appendingPathComponent("lib")
        try f.write("half done\n", "lib.txt", in: lib)
        try await f.run(["stash", "-q"], in: lib)
        #expect(await f.check() == WorktreeRemoval(hasSubmodules: true, commitsOnlyHere: ["lib"]))
    }

    @Test func repositoryOfADeinitializedSubmoduleIsChecked() async throws {
        let f = try await Fixture()
        defer { f.cleanUp() }
        let lib = f.wt.appendingPathComponent("lib")
        let libGitDir = try await f.run(["rev-parse", "--absolute-git-dir"], in: lib)
        try f.write("x\n", "lib.txt", in: lib)
        try await f.run(["commit", "-qam", "local"], in: lib)
        try await f.run(["tag", "mine"], in: lib)
        try await f.run(["switch", "-q", "--detach", "origin/main"], in: lib)
        try await f.run(["submodule", "deinit", "-q", "lib"], in: f.wt)
        // Nothing checked out, yet git still refuses: the repository is in the worktree's git dir.
        let plain = await f.remove(force: false)
        #expect(!plain.ok && plain.errorText.contains("submodules cannot be moved or removed"))
        #expect(await f.check() == WorktreeRemoval(hasSubmodules: true, commitsOnlyHere: ["lib"]))

        try await f.run(["--git-dir=\(libGitDir)", "tag", "-d", "mine"], in: f.dir)
        #expect(await f.check() == WorktreeRemoval(hasSubmodules: true))
        #expect(await f.remove(force: true).ok)
        #expect(!f.wtExists)
    }

    @Test func worktreeWithoutSubmodules() async throws {
        let f = try await Fixture(submodule: false)
        defer { f.cleanUp() }
        #expect(await f.check() == WorktreeRemoval())
        try f.write("new\n", "new.txt", in: f.wt)
        #expect(await f.check() == WorktreeRemoval(hasChanges: true))
    }

    @Test func missingFolderIsUnknown() async throws {
        let f = try await Fixture()
        defer { f.cleanUp() }
        try FileManager.default.removeItem(at: f.wt)
        #expect(await f.check() == nil)
    }
}
