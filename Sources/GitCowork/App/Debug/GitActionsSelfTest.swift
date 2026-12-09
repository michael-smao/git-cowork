import AppKit
import Foundation
import GitCoworkCore

// Debug builds only (see DebugSnapshot.swift).
#if DEBUG

/// End-to-end check of the git actions that touch the user's files or the
/// remote, with real git and no UI:
///     GITCOWORK_ACTIONS_SELFTEST=/tmp/some-empty-dir .build/debug/GitCowork
/// Pull with uncommitted changes (fast-forward, merge, rebase, a conflicting
/// autostash), merge, rejected and force pushes, deleting branches here and on
/// the remote, removing worktrees (one with a submodule), checking out a
/// branch another worktree holds, what a stash holds, Ignore, a second
/// remote, and the `file:` / `change:` search. A second clone plays the
/// teammate who pushes in between.
@MainActor
enum GitActionsSelfTest {
    static func runIfRequested() {
        guard let dir = ProcessInfo.processInfo.environment["GITCOWORK_ACTIONS_SELFTEST"] else { return }
        Task {
            let ok = await run(in: URL(fileURLWithPath: dir))
            print(ok ? "SELFTEST PASS" : "SELFTEST FAIL")
            exit(ok ? 0 : 1)
        }
    }

    private static var failures = 0

    private static func check(_ cond: Bool, _ what: String) {
        print((cond ? "  ok   " : "  FAIL ") + what)
        if !cond { failures += 1 }
    }

    private static func write(_ text: String, _ name: String, in dir: URL) {
        try? text.write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    private static func read(_ name: String, in dir: URL) -> String? {
        try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)
    }

    /// Waits until `done` holds (actions that run in their own Task).
    private static func settle(_ model: RepoModel, until done: () -> Bool) async {
        for _ in 0..<400 where !done() {
            try? await Task.sleep(for: .milliseconds(25))
        }
        while model.busy != nil { try? await Task.sleep(for: .milliseconds(25)) }
    }

    static func run(in dir: URL) async -> Bool {
        let fm = FileManager.default
        // Only ever delete a folder this test created itself (it holds a marker file).
        let marker = dir.appendingPathComponent(".git-cowork-actions-selftest")
        let contents = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
        if !contents.isEmpty {
            guard fm.fileExists(atPath: marker.path) else {
                print("Refusing to use \(dir.path): it isn't empty and wasn't created by the self-test.")
                return false
            }
            try? fm.removeItem(at: dir)
        }
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        fm.createFile(atPath: marker.path, contents: nil)
        let remote = dir.appendingPathComponent("remote.git")
        let repo = dir.appendingPathComponent("repo")
        let mate = dir.appendingPathComponent("teammate")

        await sh(["init", "-q", "--bare", "-b", "main", remote.path], in: dir)
        await sh(["init", "-q", "-b", "main", repo.path], in: dir)
        for r in [repo] {
            await sh(["config", "user.email", "me@x.com"], in: r)
            await sh(["config", "user.name", "Me"], in: r)
        }
        await sh(["remote", "add", "origin", remote.path], in: repo)
        write("one\n", "a.txt", in: repo)
        await sh(["add", "."], in: repo)
        await sh(["commit", "-qm", "one"], in: repo)
        await sh(["push", "-q", "-u", "origin", "main"], in: repo)
        await sh(["clone", "-q", remote.path, mate.path], in: dir)
        await sh(["config", "user.email", "mate@x.com"], in: mate)
        await sh(["config", "user.name", "Mate"], in: mate)

        /// The teammate commits a file and pushes.
        func matePushes(_ file: String, _ text: String) async {
            await sh(["pull", "-q", "--ff-only"], in: mate)
            write(text, file, in: mate)
            await sh(["add", "."], in: mate)
            await sh(["commit", "-qm", "mate: \(file)"], in: mate)
            await sh(["push", "-q", "origin", "main"], in: mate)
        }
        func commitHere(_ file: String, _ text: String) async {
            write(text, file, in: repo)
            await sh(["add", "--", file], in: repo)
            await sh(["commit", "-qm", "me: \(file)"], in: repo)
        }
        func head() async -> String { await sh(["rev-parse", "HEAD"], in: repo) }
        func remoteMain() async -> String { await sh(["rev-parse", "refs/heads/main"], in: remote) }
        func stashCount() async -> Int { await sh(["stash", "list"], in: repo).split(separator: "\n").count }

        let model = RepoModel(root: repo)
        await model.load()

        print("1. pull fast-forwards and keeps uncommitted changes")
        await matePushes("b.txt", "b\n")
        write("one, edited\n", "a.txt", in: repo)
        await model.refresh()
        await model.pull()
        check(await head() == remoteMain(), "main moved to the remote")
        check(read("a.txt", in: repo) == "one, edited\n", "the uncommitted edit is still there")
        check(await stashCount() == 0, "no stash left behind")
        check(model.problem == nil && model.alert == nil, "nothing to report")

        print("2. pull with both sides moved asks; Rebase keeps changes")
        await matePushes("c.txt", "c\n")
        await commitHere("d.txt", "d\n")
        await model.refresh()
        await model.pull()
        let rebaseAsk = model.confirmation
        check(rebaseAsk?.alternativeTitle == "Rebase" && rebaseAsk?.confirmTitle == "Merge", "asks Merge or Rebase")
        check(rebaseAsk?.destructive == false, "the question isn't styled as destructive")
        model.confirmation = nil
        await rebaseAsk?.alternative?()
        check(await sh(["rev-parse", "HEAD~1"], in: repo) == remoteMain(), "rebased: my commit sits on the remote's")
        check(read("d.txt", in: repo) == "d\n", "my commit's file is there")
        check(read("a.txt", in: repo) == "one, edited\n", "the uncommitted edit survived the rebase")
        check(await stashCount() == 0, "no stash left behind")

        print("3. Merge joins both sides")
        await matePushes("e.txt", "e\n")
        await commitHere("f.txt", "f\n")
        await model.refresh()
        await model.pull()
        let mergeAsk = model.confirmation
        model.confirmation = nil
        await mergeAsk?.action()
        check(await sh(["rev-list", "--parents", "-n", "1", "HEAD"], in: repo).split(separator: " ").count == 3, "a merge commit with two parents")
        check(read("a.txt", in: repo) == "one, edited\n", "the uncommitted edit survived the merge")
        await model.push()
        check(await head() == remoteMain(), "pushed")

        print("4. pull whose changes can't go back cleanly loses nothing")
        await sh(["checkout", "-q", "--", "a.txt"], in: repo)
        await matePushes("a.txt", "one, theirs\n")
        write("one, mine\n", "a.txt", in: repo)
        await model.refresh()
        await model.pull()
        check(await head() == remoteMain(), "main moved to the remote")
        let a = read("a.txt", in: repo) ?? ""
        let kept = a.contains("one, mine")
        let stashed = await stashCount() > 0
        check(kept || stashed, "my edit is in the file or in a stash")
        print("       file has my edit: \(kept), stash kept: \(stashed), conflicted: \(model.status.conflicted.map(\.path))")
        print("       problem: \(model.problem?.title ?? "none"), alert: \(model.alert?.title ?? "none")")
        check(!stashed || model.stashConflict != nil, "if the edit went to a stash, Changes says so")
        check(model.selection == .workingCopy, "Changes is shown")
        model.problem = nil; model.alert = nil; model.stashConflict = nil
        await sh(["reset", "-q", "--hard"], in: repo)
        await sh(["stash", "clear"], in: repo)
        await model.refresh()

        print("5. merge a branch with uncommitted changes")
        await sh(["switch", "-q", "-c", "topic"], in: repo)
        await commitHere("g.txt", "g\n")
        await sh(["switch", "-q", "main"], in: repo)
        write("two\n", "h.txt", in: repo)
        await model.refresh()
        await model.merge("topic")
        check(read("g.txt", in: repo) == "g\n", "merged")
        check(read("h.txt", in: repo) == "two\n", "the new uncommitted file is still there")
        try? fm.removeItem(at: repo.appendingPathComponent("h.txt"))
        await model.push()

        print("6. a rejected push explains and offers Pull, Then Push")
        await matePushes("i.txt", "i\n")
        await commitHere("j.txt", "j\n")
        await model.refresh()
        await model.push()
        let rejected = model.problem
        check(rejected?.title == "The remote has commits you don't have yet", "says the remote moved")
        check(rejected?.actions.map(\.title) == ["Force Push…", "Pull, Then Push"], "offers Force Push… and Pull, Then Push")
        model.problem = nil
        await rejected?.actions.last?.run()
        let afterPull = model.confirmation
        check(afterPull?.alternativeTitle == "Rebase", "the pull asks Merge or Rebase first")
        model.confirmation = nil
        await afterPull?.alternative?()
        await model.push()
        check(await head() == remoteMain(), "then the push goes through")

        print("7. force push asks, and refuses when the remote moved since the last fetch")
        await matePushes("k.txt", "k\n")
        let mates = await remoteMain()
        await commitHere("l.txt", "l\n")
        await model.refresh()
        model.confirmForcePush()
        let force = model.confirmation
        check(force?.destructive == true && force?.title == "Force push main?", "asks first, as destructive")
        model.confirmation = nil
        await force?.action()
        check(await remoteMain() == mates, "stale lease: the teammate's commit is still on the remote")
        model.problem = nil; model.alert = nil
        await model.fetch()
        model.confirmForcePush()
        let force2 = model.confirmation
        model.confirmation = nil
        await force2?.action()
        check(await remoteMain() == head(), "after a fetch it replaces the remote branch")
        await sh(["pull", "-q", "--rebase=false", "--no-edit"], in: mate)
        await sh(["reset", "-q", "--hard", "origin/main"], in: mate)

        print("8. delete a branch here and on the remote")
        await sh(["switch", "-q", "-c", "feat"], in: repo)
        await commitHere("m.txt", "m\n")
        await sh(["push", "-q", "-u", "origin", "feat"], in: repo)
        await sh(["switch", "-q", "main"], in: repo)
        await model.refresh()
        if let feat = model.localBranch(named: "feat") {
            model.deleteBranch(feat)
            await settle(model) { model.confirmation != nil }
            let ask = model.confirmation
            check(ask?.title == "Delete feat?", "asks first")
            check(ask?.message.contains("nothing is lost") == true, "says nothing is lost (it's on the remote)")
            check(ask?.alternativeTitle == "Delete Here and on origin", "offers deleting it on origin too")
            model.confirmation = nil
            await ask?.alternative?()
            check(await sh(["branch", "--list", "feat"], in: repo).isEmpty, "gone here")
            check(await sh(["branch", "--list", "feat"], in: remote).isEmpty, "gone on the remote")
        } else {
            check(false, "feat is listed")
        }

        print("8b. pulling a branch without upstream offers to track its remote branch")
        await sh(["push", "-q", "origin", "main:refs/heads/loose"], in: repo)
        await sh(["fetch", "-q", "origin"], in: repo)
        await sh(["switch", "-q", "--no-track", "-c", "loose", "origin/loose"], in: repo)
        await model.refresh()
        await model.pull()
        check(model.problem?.actions.first?.title == "Track origin/loose and Pull", "offers Track origin/loose and Pull")
        model.problem = nil
        await sh(["switch", "-q", "main"], in: repo)
        await model.refresh()

        print("8c. Pull on a branch that isn't checked out moves it up, without a checkout")
        await sh(["push", "-q", "origin", "main:refs/heads/side"], in: repo)
        await sh(["fetch", "-q", "origin"], in: repo)
        await sh(["branch", "-q", "--track", "side", "origin/side"], in: repo)
        func remoteSide() async -> String { await sh(["rev-parse", "refs/heads/side"], in: remote) }
        func matePushesToSide(_ file: String) async {
            await sh(["fetch", "-q", "origin"], in: mate)
            await sh(["switch", "-q", "-C", "side", "origin/side"], in: mate)
            write("x\n", file, in: mate)
            await sh(["add", "."], in: mate)
            await sh(["commit", "-qm", "mate: \(file)"], in: mate)
            await sh(["push", "-q", "origin", "side"], in: mate)
            await sh(["switch", "-q", "main"], in: mate)
        }
        await matePushesToSide("s1.txt")
        write("one, still editing\n", "a.txt", in: repo)
        await model.refresh()
        if let side = model.localBranch(named: "side"), let source = model.pullSource(for: side) {
            check(source.name == "origin/side", "pulls from the branch it follows")
            // The graph's right-click menu offers it on both badges: the local
            // branch's commit, and the remote one's further up.
            let history = HistoryTableCoordinator(model: model)
            let table = NSTableView()
            history.table = table
            history.sync(version: model.historyVersion, filter: "", searchVersion: 0, wipCount: model.status.changeCount,
                         selection: nil, revealToken: 0, worktreeInfoVersion: 0, draftSummary: "")
            func menuTitles(at sha: String) -> [String] {
                guard let row = (0..<history.rows.count).first(where: { history.commit(atRow: $0)?.id == sha }) else { return [] }
                // With several branches on a commit, each has a submenu.
                let items = history.contextMenu(forRow: row)?.items ?? []
                return items.flatMap { [$0.title] + ($0.submenu?.items.map(\.title) ?? []) }
            }
            check(menuTitles(at: side.target).contains("Pull side"), "the menu on side's commit has Pull side")
            check(menuTitles(at: source.target).contains("Pull side"), "the menu on origin/side's commit has Pull side")
            check(menuTitles(at: model.headSHA ?? "").contains("Pull main"), "the checked-out branch has Pull main")
            await model.pull(branch: side, from: source)
            check(await sh(["rev-parse", "side"], in: repo) == remoteSide(), "side moved up to the remote's commit")
            check(await sh(["branch", "--show-current"], in: repo) == "main", "main stayed checked out")
            check(read("a.txt", in: repo) == "one, still editing\n", "the uncommitted edit wasn't touched")
            check(model.problem == nil && model.confirmation == nil && model.alert == nil, "nothing to report")
        } else {
            check(false, "side is listed with its remote branch")
        }
        await sh(["checkout", "-q", "--", "a.txt"], in: repo)

        print("8d. …and offers a checkout when both sides have new commits")
        await sh(["switch", "-q", "side"], in: repo)
        await commitHere("s-mine.txt", "mine\n")
        await sh(["switch", "-q", "main"], in: repo)
        await matePushesToSide("s2.txt")
        await model.refresh()
        if let side = model.localBranch(named: "side"), let source = model.pullSource(for: side) {
            let before = await sh(["rev-parse", "side"], in: repo)
            await model.pull(branch: side, from: source)
            let ask = model.confirmation
            check(ask?.title == "side and origin/side both have new commits", "says both moved")
            check(ask?.confirmTitle == "Checkout side" && ask?.destructive == false, "offers Checkout side, not as destructive")
            check(model.problem == nil, "not shown as a failure")
            check(await sh(["rev-parse", "side"], in: repo) == before, "side wasn't moved")
            model.confirmation = nil
            await ask?.action()
            check(await sh(["branch", "--show-current"], in: repo) == "side", "Checkout side switches to it")
            check(model.confirmation?.alternativeTitle == "Rebase", "and then asks Merge or Rebase")
            model.confirmation = nil
        } else {
            check(false, "side is listed with its remote branch")
        }
        await sh(["switch", "-q", "main"], in: repo)
        await model.refresh()

        print("9. a local-only branch says what is lost")
        await sh(["switch", "-q", "-c", "only-here"], in: repo)
        await commitHere("n.txt", "n\n")
        await sh(["switch", "-q", "main"], in: repo)
        await model.refresh()
        if let only = model.localBranch(named: "only-here") {
            model.deleteBranch(only)
            await settle(model) { model.confirmation != nil }
            check(model.confirmation?.message.contains("1 commit exists only on this branch") == true, "says 1 commit goes away")
            check(model.confirmation?.alternativeTitle == nil, "no remote option without a remote branch")
            model.confirmation = nil
        } else {
            check(false, "only-here is listed")
        }

        print("10. deleting a remote branch that's already gone cleans up")
        await sh(["push", "-q", "origin", "main:refs/heads/old"], in: repo)
        await sh(["fetch", "-q", "origin"], in: repo)
        await sh(["push", "-q", "origin", "--delete", "old"], in: mate)
        await model.refresh()
        if let old = model.remoteBranch(fullName: "origin/old") {
            model.deleteBranch(old)
            let ask = model.confirmation
            model.confirmation = nil
            await ask?.action()
            check(await sh(["for-each-ref", "refs/remotes/origin/old"], in: repo).isEmpty, "the stale origin/old is gone")
            print("       says: \(model.problem?.title ?? "nothing") (info: \(model.problem?.isInfo ?? false))")
            model.problem = nil
        } else {
            check(false, "origin/old is listed")
        }

        print("11. remove worktrees")
        let wt1 = dir.appendingPathComponent("wt-clean").path
        let wt2 = dir.appendingPathComponent("wt-dirty").path
        await sh(["worktree", "add", "-q", "-b", "w1", wt1], in: repo)
        await sh(["worktree", "add", "-q", "-b", "w2", wt2], in: repo)
        write("unsaved\n", "a.txt", in: URL(fileURLWithPath: wt2))
        await model.refresh()
        if let main = model.worktrees.first(where: \.isMain) {
            model.removeWorktree(main)
            check(model.confirmation == nil, "the main worktree can't be removed")
        }
        if let w = model.worktrees.first(where: { $0.path.hasSuffix("wt-clean") }) {
            model.removeWorktree(w)
            await settle(model) { model.confirmation != nil }
            let ask = model.confirmation
            check(ask?.message.contains("Deletes the folder") == true, "clean: says it deletes the folder, the branch stays")
            model.confirmation = nil
            await ask?.action()
            await settle(model) { !fm.fileExists(atPath: wt1) }
            check(!fm.fileExists(atPath: wt1), "clean worktree's folder is gone")
            check(!(await sh(["branch", "--list", "w1"], in: repo)).isEmpty, "its branch stays")
        } else {
            check(false, "wt-clean is listed")
        }
        await settle(model) { model.worktreeInfo[wt2] != nil }
        if let w = model.worktrees.first(where: { $0.path.hasSuffix("wt-dirty") }) {
            model.removeWorktree(w)
            await settle(model) { model.confirmation != nil }
            let ask = model.confirmation
            check(ask?.message.contains("will be lost") == true, "dirty: warns that the changes will be lost")
            model.confirmation = nil
            await ask?.action()
            await settle(model) { !fm.fileExists(atPath: wt2) }
            check(!fm.fileExists(atPath: wt2), "dirty worktree's folder is gone after confirming")
        } else {
            check(false, "wt-dirty is listed")
        }
        check(fm.fileExists(atPath: repo.appendingPathComponent("a.txt").path), "the main worktree is untouched")

        print("12. a branch a linked worktree holds: open that worktree, or take it back")
        let wt3 = dir.appendingPathComponent("wt-three").path
        await sh(["worktree", "add", "-q", "-b", "w3", wt3], in: repo)
        write("unsaved in wt-three\n", "a.txt", in: URL(fileURLWithPath: wt3))
        await model.refresh()
        var opened: String?
        model.openWorktree = { opened = $0 }
        let same = { (a: String?, b: String) in
            a.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path } == URL(fileURLWithPath: b).resolvingSymlinksInPath().path
        }
        if let w3 = model.localBranch(named: "w3") {
            await model.checkout(w3)
            let ask = model.confirmation
            check(ask?.confirmTitle == "Check Out Here" && ask?.alternativeTitle != nil, "asks: check out here or open the worktree")
            model.confirmation = nil
            await ask?.alternative?()
            check(same(opened, wt3), "Open Worktree asked the window to open wt-three")
            check(await sh(["branch", "--show-current"], in: repo) == "main", "this worktree stayed on main")
            await model.checkout(w3)
            let take = model.confirmation
            model.confirmation = nil
            await take?.action()
            check(await sh(["branch", "--show-current"], in: repo) == "w3", "Check Out Here: w3 is checked out in the main worktree")
            check(await sh(["branch", "--show-current"], in: URL(fileURLWithPath: wt3)).isEmpty, "wt-three let go of it (detached HEAD)")
            check(read("a.txt", in: URL(fileURLWithPath: wt3)) == "unsaved in wt-three\n", "wt-three kept its uncommitted change")
            await sh(["switch", "-q", "main"], in: repo)
        } else {
            check(false, "w3 is listed")
        }
        model.openWorktree = nil

        print("12b. switching branches in a linked worktree asks whether the main worktree was meant")
        await sh(["branch", "w4-free"], in: repo)
        let linked = RepoModel(root: URL(fileURLWithPath: wt3))
        await linked.load()
        opened = nil
        linked.openWorktree = { opened = $0 }
        if let free = linked.localBranch(named: "w4-free"), let main = linked.localBranch(named: "main") {
            await linked.checkout(free)
            let ask = linked.confirmation
            check(ask?.confirmTitle == "Check Out in Main Worktree", "asks: main worktree or this one")
            linked.confirmation = nil
            await ask?.action()
            check(await sh(["branch", "--show-current"], in: repo) == "w4-free", "checked out in the main worktree")
            check(same(opened, repo.path), "and went there")
            check(await sh(["branch", "--show-current"], in: URL(fileURLWithPath: wt3)).isEmpty, "the linked worktree didn't change")
            await sh(["switch", "-q", "main"], in: repo)
            await linked.refresh()
            opened = nil
            await linked.checkout(main)
            check(linked.confirmation == nil && same(opened, repo.path), "the main worktree's branch: goes there, no question")
            await linked.checkout(free)
            let here = linked.confirmation
            linked.confirmation = nil
            await here?.alternative?()
            check(await sh(["branch", "--show-current"], in: URL(fileURLWithPath: wt3)) == "w4-free", "Check Out in This Worktree")
        } else {
            check(false, "w4-free and main are listed in the linked worktree")
        }
        linked.openWorktree = nil
        linked.stopWatching()
        await sh(["worktree", "remove", "--force", wt3], in: repo)
        await model.refresh()

        print("13. a stash shows its changes and its new files, and Pop brings them back")
        await sh(["reset", "-q", "--hard"], in: repo)
        await sh(["clean", "-qfd"], in: repo)
        write("one, stashed\n", "a.txt", in: repo)
        write("brand new\n", "new.txt", in: repo)
        await model.refresh()
        await model.stash(message: "half done")
        check(model.status.isClean, "the working copy is clean after stashing")
        if let stash = model.stashes.first, let contents = await model.stashContents(stash) {
            check(stash.title == "half done" && stash.branch == "main", "the stash knows its message and branch")
            check(contents.files.map(\.path) == ["a.txt", "new.txt"], "lists the changed file, then the new one")
            let changed = contents.files[0], added = contents.files[1]
            check(contents.source(of: changed).id == stash.sha, "the changed file is diffed against the commit the stash was made on")
            check(contents.source(of: added).id != stash.sha && contents.source(of: added).parents.isEmpty,
                  "the new file comes from the stash's commit of untracked files")
            let diff = String(decoding: await DiffLoader.commit(contents.source(of: changed), file: changed, root: repo), as: UTF8.self)
            check(diff.contains("+one, stashed"), "the changed file's diff shows the stashed line")
            let newDiff = String(decoding: await DiffLoader.commit(contents.source(of: added), file: added, root: repo), as: UTF8.self)
            check(newDiff.contains("+brand new"), "the new file's diff shows its content")
            model.selection = .stash(stash.sha)
            await model.popStash(stash)
            check(model.stashes.isEmpty, "Pop removed the stash")
            check(model.selection == .workingCopy, "and the panel moved on to the changes it brought back")
            check(read("a.txt", in: repo) == "one, stashed\n" && read("new.txt", in: repo) == "brand new\n", "both files are back")
        } else {
            check(false, "the stash is listed and readable")
        }
        await sh(["reset", "-q", "--hard"], in: repo)
        await sh(["clean", "-qfd"], in: repo)

        print("14. Ignore adds to .gitignore and the files leave Changes")
        try? fm.createDirectory(at: repo.appendingPathComponent("tmp"), withIntermediateDirectories: true)
        write("noise\n", "junk.log", in: repo)
        write("x\n", "tmp/cache.bin", in: repo)
        await model.refresh()
        check(Set(model.status.untracked.map(\.path)) == ["junk.log", "tmp/cache.bin"], "both new files are listed")
        await model.ignore([GitIgnore.pattern(forFile: "junk.log")])
        check(model.status.untracked.map(\.path).sorted() == [".gitignore", "tmp/cache.bin"], "junk.log is gone, .gitignore is new")
        await model.ignore([GitIgnore.pattern(forFolder: "tmp")])
        check(model.status.untracked.map(\.path) == [".gitignore"], "the folder's file is gone too")
        await model.ignore([GitIgnore.pattern(forFile: "junk.log"), GitIgnore.pattern(forFolder: "tmp")])
        check(read(".gitignore", in: repo) == "/junk.log\n/tmp/\n", "each pattern is in the file once")
        check(fm.fileExists(atPath: repo.appendingPathComponent("junk.log").path), "the ignored file itself is untouched")
        await sh(["clean", "-qfdx"], in: repo)
        await model.refresh()

        print("15. add, fetch, rename, edit and remove a second remote")
        let fork = dir.appendingPathComponent("fork.git")
        await sh(["clone", "-q", "--bare", remote.path, fork.path], in: dir)
        check(await model.addRemote(name: "fork", url: fork.path), "added")
        check(model.remoteNames == ["fork", "origin"] || model.remoteNames == ["origin", "fork"], "both remotes are listed")
        await model.fetch(remote: "fork")
        check(model.remoteBranch(fullName: "fork/main") != nil, "its branches are here after the fetch")
        await sh(["config", "cowork.remote", "fork"], in: repo)
        check(await model.editRemote("fork", name: "mine", url: fork.path), "renamed")
        check(model.remoteNames.contains("mine") && !model.remoteNames.contains("fork"), "listed under the new name")
        check(model.remoteBranch(fullName: "mine/main") != nil, "its branches follow")
        check(await sh(["config", "--get", "cowork.remote"], in: repo) == "mine", "tasks keep syncing with it under the new name")
        check(await model.editRemote("mine", name: "mine", url: mate.path), "URL changed")
        check(model.remotes.first { $0.name == "mine" }?.url == mate.path, "the new URL is listed")
        check(await !model.addRemote(name: "mine", url: fork.path, quiet: true), "a second remote of the same name is refused")
        model.problem = nil
        await sh(["config", "--unset", "cowork.remote"], in: repo)
        await sh(["branch", "-q", "--track", "follows-mine", "mine/main"], in: repo)
        await model.refresh()
        model.removeRemote("mine")
        let removal = model.confirmation
        check(removal?.title == "Remove remote mine?" && removal?.destructive == true, "removing asks first, as destructive")
        check(removal?.message.contains("1 local branch pushes to and pulls from it") == true, "and says a local branch follows it")
        model.confirmation = nil
        await removal?.action()
        check(model.remoteNames == ["origin"], "only origin is left")
        check(model.remoteBranch(fullName: "mine/main") == nil, "its branches are gone")
        check(model.localBranch(named: "follows-mine") != nil, "the local branch stays")
        check(await head() == sh(["rev-parse", "origin/main"], in: repo), "origin and main are untouched")

        print("16. file: and change: search the whole history")
        write("let zebraStripe = 1\n", "zoo.swift", in: repo)
        await sh(["add", "--", "zoo.swift"], in: repo)
        await sh(["commit", "-qm", "Add the zoo"], in: repo)
        await model.refresh()
        await model.searchHistory(CommitQuery("file:ZOO"))
        check(model.historySearch?.commits.map(\.subject) == ["Add the zoo"], "file: finds the commit by a part of the path, whatever the case")
        check(model.historySearch?.running == false, "and says it's done")
        await model.searchHistory(CommitQuery("change:ZEBRAstripe"))
        check(model.historySearch?.commits.map(\.subject) == ["Add the zoo"], "change: finds the commit that added the text")
        await model.searchHistory(CommitQuery("change:\"no such text anywhere\""))
        check(model.historySearch?.commits.isEmpty == true, "nothing found is an empty result")
        await model.searchHistory(CommitQuery("file:g.txt change:g"))
        check(model.historySearch?.commits.map(\.subject) == ["me: g.txt"], "both terms together narrow it down")
        await model.searchHistory(CommitQuery("zoo"))
        check(model.historySearch == nil, "plain words clear the search")
        check(model.commit(await head())?.subject == "Add the zoo", "loaded commits are still found by sha")
        let slow = Task { await model.searchHistory(CommitQuery("change:zebra")) }
        slow.cancel()
        await slow.value
        check(model.historySearch?.commits.isEmpty == true, "a search that was typed over leaves no result behind")

        print("17. a branch whose upstream has another name asks where to push")
        await sh(["push", "-q", "origin", "HEAD:refs/heads/feat/remote-name"], in: repo)
        await sh(["fetch", "-q", "origin"], in: repo)
        await sh(["switch", "-q", "-c", "feat-local", "--track", "origin/feat/remote-name"], in: repo)
        await commitHere("h.txt", "h\n")
        await model.refresh()
        await model.push()
        let whereAsk = model.confirmation
        check(whereAsk?.alternative != nil && whereAsk?.destructive == false, "asks: the upstream, or a new branch of the same name")
        check(whereAsk?.confirmTitle == "Push as origin/feat-local" && whereAsk?.alternativeTitle == "Push to origin/feat/remote-name",
              "the new branch is the default, the upstream the second choice")
        check(await sh(["rev-parse", "refs/heads/feat/remote-name"], in: remote) != (await head()), "nothing pushed before answering")
        model.confirmation = nil
        await whereAsk?.alternative?()
        check(await sh(["rev-parse", "refs/heads/feat/remote-name"], in: remote) == (await head()), "pushed to the upstream")
        await commitHere("h2.txt", "h2\n")
        await model.refresh()
        await model.push()
        let secondAsk = model.confirmation
        model.confirmation = nil
        await secondAsk?.action()
        check(await sh(["rev-parse", "refs/heads/feat-local"], in: remote) == (await head()), "or to a new branch of the same name")
        await model.refresh()
        check(model.status.upstream == "origin/feat-local", "which it follows from now on")
        await model.push()
        check(model.confirmation == nil && model.problem == nil, "then pushes without asking")

        print("18. staging or unstaging the open file opens the next one in its list")
        write("h, edited\n", "h.txt", in: repo)
        write("n1\n", "n1.txt", in: repo)
        write("n2\n", "n2.txt", in: repo)
        await model.refresh()
        func shown() -> [FileChange] { let st = model.status; return st.conflicted + st.unstaged + st.untracked + st.staged }
        func row(_ path: String, _ area: ChangeArea) -> FileChange? { shown().first { $0.path == path && $0.area == area } }
        func openID() -> String? { if case .working(let f) = model.openDiff { f.id } else { nil } }
        /// Opens `path` in `area`, then presses the Stage / Unstage button of `pressing` (default: the same file).
        func toggleOpen(_ path: String, _ area: ChangeArea, pressing other: String? = nil) async {
            guard let open = row(path, area) else { check(false, "\(path) is listed as \(area.rawValue)"); return }
            model.openDiff = .working(open)
            let pressed = other.flatMap { row($0, area) } ?? open
            await model.toggleStaged([pressed], shown: shown())
        }
        check(shown().map(\.id) == ["unstaged:h.txt", "untracked:n1.txt", "untracked:n2.txt"], "h.txt is changed, n1 and n2 are new")
        await toggleOpen("n1.txt", .untracked)
        check(openID() == "untracked:n2.txt", "staging n1 opens the file below it, n2")
        await toggleOpen("n2.txt", .untracked)
        check(openID() == "unstaged:h.txt", "staging the last one opens the one above it, h.txt")
        await toggleOpen("h.txt", .unstaged)
        check(model.status.unstaged.isEmpty && model.status.untracked.isEmpty, "everything is staged")
        check(openID() == "unstaged:h.txt", "with nothing left to stage, the diff stays on h.txt (the panel follows it to Staged files)")
        check(model.status.staged.map(\.path) == ["h.txt", "n1.txt", "n2.txt"], "all three are in Staged files")
        await toggleOpen("n1.txt", .staged)
        check(openID() == "staged:n2.txt", "unstaging n1 opens the staged file below it, n2")
        await toggleOpen("h.txt", .staged, pressing: "n2.txt")
        check(openID() == "staged:h.txt", "unstaging another file leaves the open diff alone")
        check(row("n2.txt", .untracked) != nil, "and n2 is unstaged")
        model.openDiff = nil
        await sh(["reset", "-q", "--hard"], in: repo)
        await sh(["clean", "-qfd"], in: repo)
        await model.refresh()

        print("19. a tab whose worktree is removed elsewhere moves to the main worktree")
        let wt4 = dir.appendingPathComponent("wt-four").path
        await sh(["worktree", "add", "-q", "-b", "w4", wt4], in: repo)
        let inWorktree = RepoModel(root: URL(fileURLWithPath: wt4))
        await inWorktree.load()
        let commitsBefore = inWorktree.commits.count
        var leftFor: [String] = []
        inWorktree.openWorktree = { leftFor.append($0) }
        // Removed from a terminal (or by an agent), not from this tab.
        await sh(["worktree", "remove", wt4], in: repo)
        await inWorktree.refresh()
        await inWorktree.refresh()
        check(leftFor.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
              == [repo.resolvingSymlinksInPath().path], "asked the window once to show the main worktree")
        check(inWorktree.commits.count == commitsBefore && commitsBefore > 0, "the history isn't emptied meanwhile")
        check(inWorktree.loadError == nil, "no error shown")
        inWorktree.stopWatching()

        print("20. with no window to move, the tab says its folder is gone")
        let wt5 = dir.appendingPathComponent("wt-five").path
        await sh(["worktree", "add", "-q", "-b", "w5", wt5], in: repo)
        let orphan = RepoModel(root: URL(fileURLWithPath: wt5))
        await orphan.load()
        await sh(["worktree", "remove", wt5], in: repo)
        await orphan.refresh()
        check(orphan.loadError?.contains("wt-five") == true, "says the folder no longer exists")
        orphan.stopWatching()

        print("21. a worktree with a submodule: clean goes without git's refusal, changes in it are said first")
        // Git refuses any worktree with a submodule unless --force, which
        // would also delete changes without asking (WorktreeRemoval).
        let lib = dir.appendingPathComponent("lib")
        let sup = dir.appendingPathComponent("with-submodule")
        let file = ["-c", "protocol.file.allow=always"], unsigned = ["-c", "commit.gpgsign=false"]
        for (r, name) in [(lib, "lib.txt"), (sup, "a.txt")] {
            await sh(["init", "-q", "-b", "main", r.path], in: dir)
            await sh(["config", "user.email", "me@x.com"], in: r)
            await sh(["config", "user.name", "Me"], in: r)
            write("\(name)\n", name, in: r)
            await sh(["add", "."], in: r)
            await sh(unsigned + ["commit", "-qm", name], in: r)
        }
        await sh(file + ["submodule", "add", "-q", lib.path, "lib"], in: sup)
        await sh(unsigned + ["commit", "-qm", "lib"], in: sup)
        let subClean = dir.appendingPathComponent("wt-sub-clean").path
        let subDirty = dir.appendingPathComponent("wt-sub-dirty").path
        let subLate = dir.appendingPathComponent("wt-sub-late").path
        for (path, branch) in [(subClean, "s1"), (subDirty, "s2"), (subLate, "s3")] {
            await sh(["worktree", "add", "-q", "-b", branch, path], in: sup)
            await sh(file + ["submodule", "update", "--init", "-q"], in: URL(fileURLWithPath: path))
        }
        write("draft\n", "lib/notes.txt", in: URL(fileURLWithPath: subDirty))
        let withSub = RepoModel(root: sup)
        await withSub.load()
        if let w = withSub.worktrees.first(where: { $0.path.hasSuffix("wt-sub-clean") }) {
            withSub.removeWorktree(w)
            await settle(withSub) { withSub.confirmation != nil }
            let ask = withSub.confirmation
            check(ask?.message.contains("Deletes the folder") == true && ask?.message.contains("lost") == false,
                  "clean with a submodule: nothing said to be lost")
            withSub.confirmation = nil
            await ask?.action()
            await settle(withSub) { !fm.fileExists(atPath: subClean) }
            check(!fm.fileExists(atPath: subClean), "its folder is gone, without git's refusal")
            check(withSub.alert == nil && withSub.problem == nil && withSub.confirmation == nil, "nothing else asked or reported")
        } else {
            check(false, "wt-sub-clean is listed")
        }
        if let w = withSub.worktrees.first(where: { $0.path.hasSuffix("wt-sub-dirty") }),
           let s2 = withSub.localBranch(named: "s2") {
            withSub.removeWorktreeAndDeleteBranch(w, branch: s2)
            await settle(withSub) { withSub.confirmation != nil }
            let ask = withSub.confirmation
            check(ask?.message.contains("will be lost") == true, "a new file in its submodule: warns that it will be lost")
            check(fm.fileExists(atPath: subDirty), "nothing removed before the answer")
            withSub.confirmation = nil
            await ask?.action()
            await settle(withSub) { !fm.fileExists(atPath: subDirty) }
            check(!fm.fileExists(atPath: subDirty), "gone after confirming")
            check(await sh(["branch", "--list", "s2"], in: sup).isEmpty, "and its branch deleted")
        } else {
            check(false, "wt-sub-dirty and s2 are listed")
        }
        if let w = withSub.worktrees.first(where: { $0.path.hasSuffix("wt-sub-late") }) {
            withSub.removeWorktree(w)
            await settle(withSub) { withSub.confirmation != nil }
            let ask = withSub.confirmation
            check(ask?.message.contains("lost") == false, "clean when asked")
            // Written while the question was open: it asks again instead of forcing.
            write("late\n", "lib/late.txt", in: URL(fileURLWithPath: subLate))
            withSub.confirmation = nil
            await ask?.action()
            await settle(withSub) { withSub.confirmation != nil }
            check(fm.fileExists(atPath: subLate + "/lib/late.txt"), "the new file is still there")
            check(withSub.confirmation?.message.contains("will be lost") == true, "asks again, saying it will be lost")
            withSub.confirmation = nil
        } else {
            check(false, "wt-sub-late is listed")
        }
        withSub.stopWatching()

        model.stopWatching()
        return failures == 0
    }
}

#endif
