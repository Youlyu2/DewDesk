import Foundation

@main
enum ProjectSyncTests {
    static var checks = 0
    static func expect(_ value: @autoclosure () -> Bool, _ message: String) {
        checks += 1
        if !value() { fatalError("FAIL: \(message)") }
    }
    @discardableResult
    static func git(_ arguments: String..., at path: String) -> String {
        let result = LocalCommand.run("/usr/bin/git", ["-C", path, "-c", "user.name=t", "-c", "user.email=t@example.com",
            "-c", "init.defaultBranch=main", "-c", "commit.gpgsign=false", "-c", "protocol.file.allow=always"] + arguments, timeout: 30)
        if !result.succeeded { fatalError("git \(arguments) failed in \(path): \(result.errorOutput)") }
        return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    static func write(_ text: String, _ path: String) { try! Data(text.utf8).write(to: URL(fileURLWithPath: path)) }
    static func wait(for controller: ProjectSyncController) {
        let deadline = Date().addingTimeInterval(60)
        repeat { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) } while controller.isBusy && Date() < deadline
        if controller.isBusy { fatalError("FAIL: the controller never finished") }
    }

    static func main() throws {
        // Reading `git status --porcelain=v2 --branch`.
        func parse(_ text: String) -> ProjectCheckout? {
            ProjectCheckout.parse(status: text, path: "/p", name: "p", repository: "/p/.git")
        }
        var c = parse("# branch.oid 0123456789abcdef\n# branch.head main\n# branch.upstream origin/main\n# branch.ab +0 -3\n")!
        expect(c.branch == "main" && c.head == "01234567" && c.upstream == "origin/main" && c.behind == 3 && c.ahead == 0 && c.changes == 0,
               "branch, upstream and counts are read")
        expect(c.canFastForward && c.needsAttention && c.summary == "落后 3", "a clean branch behind its upstream can fast-forward")
        c = parse("# branch.oid abc\n# branch.head main\n# branch.upstream origin/main\n# branch.ab +2 -3\n1 .M N... 100644 100644 100644 a b f.txt\n? new.txt\n2 R. N... 1 1 1 a b R100 x\ty\nu UU N... 1 1 1 1 a b c z\n")!
        expect(c.ahead == 2 && c.behind == 3 && c.changes == 4 && !c.canFastForward && c.summary == "落后 3 · 领先 2 · 4 处未提交",
               "local commits or edits rule a fast-forward out")
        c = parse("# branch.oid abc\n# branch.head main\n# branch.upstream origin/main\n# branch.ab +0 -1\n? scratch\n")!
        expect(!c.canFastForward, "even one untracked file keeps the tree from being moved")
        c = parse("# branch.oid abc\n# branch.head topic\n# branch.upstream origin/topic\n")!
        expect(c.upstreamGone && !c.canFastForward && c.needsAttention && c.summary == "远端分支已删除", "an upstream that no longer exists is said so")
        c = parse("# branch.oid abc\n# branch.head local\n")!
        expect(c.upstream == nil && !c.needsAttention && c.summary == "没有上游分支", "a purely local branch needs nothing")
        c = parse("# branch.oid 89abcdef0123\n# branch.head (detached)\n")!
        expect(c.branch == nil && c.branchLabel == "游离 89abcdef" && !c.canFastForward, "a detached HEAD is never moved")
        c = parse("# branch.oid abc\n# branch.head main\n# branch.upstream origin/main\n# branch.ab +0 -0\n")!
        expect(!c.needsAttention && c.summary == "与远端一致", "level with the remote")
        expect(parse("fatal: not a git repository") == nil && parse("") == nil, "anything else is not a checkout")

        func failure(_ stderr: String, timedOut: Bool = false) -> String {
            ProjectGit.reason(for: CommandResult(status: 128, output: "", errorOutput: stderr, timedOut: timedOut))
        }
        expect(failure("git@host: Permission denied (gssapi-with-mic).\nfatal: Could not read from remote repository.") == "认证失败：在终端运行 kinit 后再试",
               "an expired ticket is explained with what to do")
        expect(failure("fatal: '/x.git' does not appear to be a git repository\nfatal: Could not read from remote repository.\n\nPlease make sure you have the correct access rights\nand the repository exists.")
               == "fatal: '/x.git' does not appear to be a git repository", "a missing remote is not mistaken for a login problem")
        expect(failure("ssh: Could not resolve host code.example: nodename nor servname provided") == "连不上远端"
               && failure("", timedOut: true) == "超时" && failure("warning: x\nfatal: bad object") == "fatal: bad object"
               && failure("") == "git 退出码 128", "other failures are named briefly")

        // Real repositories in a scratch folder.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("projects-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let work = folder.appendingPathComponent("work").path, remote = folder.appendingPathComponent("remote").path
        for path in [work, remote, work + "/notes", work + "/.hidden"] {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        }
        git("init", "--bare", "-b", "main", "origin.git", at: remote)
        git("clone", "-q", remote + "/origin.git", "seed", at: folder.path)
        let seed = folder.appendingPathComponent("seed").path
        write("one\n", seed + "/a.txt")
        git("add", ".", at: seed); git("commit", "-q", "-m", "one", at: seed); git("push", "-q", "-u", "origin", "main", at: seed)
        git("clone", "-q", remote + "/origin.git", "app", at: work)
        git("worktree", "add", "-q", "-b", "feature", "../app_feature", at: work + "/app")
        git("worktree", "add", "-q", "-b", "fix", "../.worktrees/app-fix", at: work + "/app")
        git("init", "-q", "-b", "main", "tools", at: work)
        write("x\n", work + "/tools/x.txt")
        git("add", ".", at: work + "/tools"); git("commit", "-q", "-m", "x", at: work + "/tools")
        git("remote", "add", "origin", folder.appendingPathComponent("gone.git").path, at: work + "/tools")

        let found = ProjectDiscovery.checkouts(under: [work, work, folder.appendingPathComponent("nowhere").path])
        expect(found.map(\.name) == ["app", "app_feature", "tools", ".worktrees/app-fix"],
               "direct children and .worktrees are found once; plain folders and hidden ones are not: \(found.map(\.name))")
        expect(ProjectDiscovery.checkouts(under: [work + "/app"]).map(\.name) == ["app"], "a root that is itself a checkout is one project")
        let home = NSHomeDirectory()
        expect(ProjectDiscovery.isPrivacyProtected(home + "/Downloads") && ProjectDiscovery.isPrivacyProtected(home + "/Desktop/x")
               && ProjectDiscovery.isPrivacyProtected(home + "/Library/Mobile Documents/com~apple~CloudDocs")
               && !ProjectDiscovery.isPrivacyProtected(home + "/Documents/projects") && !ProjectDiscovery.isPrivacyProtected(home + "/DownloadsX"),
               "folders behind a macOS privacy prompt are recognised, and only those")
        expect(ProjectDiscovery.checkouts(under: [home + "/Downloads", home + "/Desktop"]).isEmpty,
               "they are never scanned, so DewDesk never asks for them")
        let shared = ProjectDiscovery.repository(of: found[0].path)
        expect(shared != nil && shared == ProjectDiscovery.repository(of: found[1].path) && shared == ProjectDiscovery.repository(of: found[3].path)
               && ProjectDiscovery.repository(of: found[2].path) != shared, "worktrees are grouped with their repository without running git")
        expect(ProjectDiscovery.repositoryName(for: shared!) == "app" && ProjectDiscovery.repositoryName(for: "/x/origin.git") == "origin"
               && ProjectDiscovery.repository(of: work + "/notes") == nil, "a repository is named after its folder")

        var roots = [work]
        let controller = ProjectSyncController(roots: { roots })
        var changes = 0
        controller.onChange = { changes += 1 }
        expect(controller.headline == "还没有看过项目" && !controller.isBusy, "nothing is read before it is asked for")
        controller.refresh()
        expect(controller.activity == .scanning, "a scan is visible as soon as it starts")
        wait(for: controller)
        expect(changes >= 2 && controller.repositories.map(\.name) == ["app", "tools"] && controller.checkoutCount == 4,
               "two repositories, four working copies")
        expect(controller.headline == "2 个仓库 · 4 个工作区" && controller.attentionCount == 0, "everything is level to begin with")
        let app = controller.repositories[0]
        expect(app.checkouts.map(\.name) == [".worktrees/app-fix", "app", "app_feature"] && app.checkouts[1].branch == "main"
               && app.checkouts[1].upstream == "origin/main" && app.checkouts[2].summary == "没有上游分支", "each working copy reports its own branch")

        // The remote moves on; a local-only edit and a local commit appear.
        write("two\n", seed + "/a.txt")
        git("commit", "-q", "-am", "two", at: seed); git("push", "-q", at: seed)
        write("draft\n", work + "/app_feature/draft.txt")
        controller.refresh(maximumAge: 3600)
        expect(!controller.isBusy, "a fresh scan is not repeated")
        controller.refresh()
        wait(for: controller)
        expect(controller.repositories[0].checkouts.first { $0.name == "app" }?.behind == 0, "without a fetch the remote's new commit is unknown")
        expect(controller.repositories[0].checkouts.first?.name == "app_feature" && controller.repositories[0].checkouts[0].changes == 1,
               "the working copy with uncommitted work is listed first")

        let headBefore = git("rev-parse", "HEAD", at: work + "/app")
        controller.syncAll()
        expect(controller.isBusy, "a sync is visible as soon as it starts")
        controller.syncAll(); controller.refresh(); controller.fastForwardAll()
        wait(for: controller)
        var main = controller.repositories[0].checkouts.first { $0.name == "app" }!
        expect(main.behind == 1 && main.canFastForward && controller.behindCount == 1, "after a fetch the branch is known to be one commit behind")
        expect(git("rev-parse", "HEAD", at: work + "/app") == headBefore && git("status", "--porcelain", at: work + "/app").isEmpty,
               "fetching moves nothing in the working copy")
        expect(controller.message == "已拉取 1 个仓库，1 个失败"
               && controller.repositories.first { $0.name == "tools" }?.fetchError?.hasPrefix("fatal: ") == true
               && controller.repositories[0].fetchError == nil && controller.repositories[0].fetchedAt != nil,
               "a repository whose remote is gone reports why; the others are fetched: \(controller.message ?? "nil")")
        expect(controller.headline == "2 个仓库 · 4 个工作区 · 1 个落后远端 · 1 个有未提交改动", "the headline counts what needs attention")
        controller.refresh()
        wait(for: controller)
        expect(controller.repositories.first { $0.name == "tools" }?.fetchError != nil, "a failed fetch stays visible until the next fetch")

        // Fast-forward only where nothing can be lost.
        write("mine\n", work + "/app/local.txt")
        controller.fastForward(main)
        wait(for: controller)
        expect(git("rev-parse", "HEAD", at: work + "/app") == headBefore && controller.message == "app：状态已经变了，没有快进",
               "a working copy edited since the scan is left alone")
        try FileManager.default.removeItem(atPath: work + "/app/local.txt")
        controller.refresh(); wait(for: controller)
        main = controller.repositories[0].checkouts.first { $0.name == "app" }!
        controller.fastForwardAll()
        expect(controller.activity == .fastForwarding("1 个工作区"), "only the one that qualifies is moved")
        wait(for: controller)
        expect(git("rev-parse", "HEAD", at: work + "/app") == git("rev-parse", "HEAD", at: seed) && controller.message == "已快进 1 个工作区"
               && controller.behindCount == 0, "the clean branch now matches the remote")
        expect(FileManager.default.fileExists(atPath: work + "/app_feature/draft.txt")
               && git("rev-parse", "--abbrev-ref", "HEAD", at: work + "/app_feature") == "feature", "other working copies are untouched")
        controller.fastForwardAll()
        expect(!controller.isBusy, "with nothing to move, nothing runs")

        // Local commits are never merged for the person.
        write("local\n", work + "/app/b.txt")
        git("add", ".", at: work + "/app"); git("commit", "-q", "-m", "local", at: work + "/app")
        write("three\n", seed + "/a.txt")
        git("commit", "-q", "-am", "three", at: seed); git("push", "-q", at: seed)
        controller.syncAll(); wait(for: controller)
        main = controller.repositories[0].checkouts.first { $0.name == "app" }!
        expect(main.ahead == 1 && main.behind == 1 && !main.canFastForward && main.summary == "落后 1 · 领先 1", "a diverged branch is reported, not touched")
        let diverged = git("rev-parse", "HEAD", at: work + "/app")
        var forced = main; forced.ahead = 0
        controller.fastForward(forced); wait(for: controller)
        expect(git("rev-parse", "HEAD", at: work + "/app") == diverged, "a stale claim that it is safe is checked again and refused")

        roots = []
        controller.refresh(); wait(for: controller)
        expect(controller.headline == "没有找到 git 项目" && controller.repositories.isEmpty, "no roots, no projects")
        controller.syncAll(); wait(for: controller)
        expect(controller.message == "没有找到 git 项目", "and nothing to fetch")

        // The runner itself.
        let slow = LocalCommand.run("/bin/sleep", ["30"], timeout: 0.3)
        expect(slow.timedOut && !slow.succeeded, "a command that overruns is stopped")
        let echoed = LocalCommand.run("/bin/cat", [], input: Data("hello".utf8), timeout: 5)
        expect(echoed.succeeded && echoed.output == "hello", "standard input reaches the command")
        expect(LocalCommand.run("/bin/sh", ["-c", "echo out; echo err >&2; exit 3"], timeout: 5)
               == CommandResult(status: 3, output: "out\n", errorOutput: "err\n"), "output, errors and the exit status are kept apart")
        expect(LocalCommand.run("/nonexistent/tool", [], timeout: 1).status == -1, "a missing tool is a failure, not a crash")
        expect(LocalCommand.run("/bin/sh", ["-c", "sleep 20 & echo started"], timeout: 5).output == "started\n",
               "a background child that keeps the pipe open does not hold the caller")

        print("PASS: \(checks) project sync checks (scratch repositories only)")
    }
}
