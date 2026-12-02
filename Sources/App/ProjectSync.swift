import Foundation

/// One working copy: a clone, or one worktree of a repository.
struct ProjectCheckout: Equatable {
    var path: String
    /// The folder as the person knows it, relative to the project root it was found under.
    var name: String
    /// The repository's shared git directory; worktrees of one repository share it.
    var repository: String
    /// Nil while HEAD is detached.
    var branch: String?
    var head: String
    var upstream: String?
    /// An upstream is configured but no longer exists on the remote.
    var upstreamGone = false
    var ahead = 0
    var behind = 0
    /// Changed, staged and untracked files.
    var changes = 0

    /// A fast-forward can lose nothing: no local commits to merge, no edits to
    /// overwrite, and a real upstream ahead of the branch.
    var canFastForward: Bool {
        branch != nil && upstream != nil && !upstreamGone && behind > 0 && ahead == 0 && changes == 0
    }
    var needsAttention: Bool { behind > 0 || ahead > 0 || changes > 0 || upstreamGone }

    var branchLabel: String { branch ?? "游离 \(head)" }

    var summary: String {
        var parts: [String] = []
        if behind > 0 { parts.append("落后 \(behind)") }
        if ahead > 0 { parts.append("领先 \(ahead)") }
        if changes > 0 { parts.append("\(changes) 处未提交") }
        if upstreamGone { parts.append("远端分支已删除") }
        else if upstream == nil, branch != nil { parts.append("没有上游分支") }
        return parts.isEmpty ? "与远端一致" : parts.joined(separator: " · ")
    }

    /// `git status --porcelain=v2 --branch`.
    static func parse(status text: String, path: String, name: String, repository: String) -> ProjectCheckout? {
        var checkout = ProjectCheckout(path: path, name: name, repository: repository, head: "")
        var sawHead = false, sawCounts = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            if line.hasPrefix("# branch.oid ") {
                let oid = line.dropFirst("# branch.oid ".count)
                checkout.head = oid == "(initial)" ? "空仓库" : String(oid.prefix(8))
            } else if line.hasPrefix("# branch.head ") {
                let head = String(line.dropFirst("# branch.head ".count))
                checkout.branch = head == "(detached)" ? nil : String(head.prefix(200))
                sawHead = true
            } else if line.hasPrefix("# branch.upstream ") {
                checkout.upstream = String(line.dropFirst("# branch.upstream ".count).prefix(200))
            } else if line.hasPrefix("# branch.ab ") {
                let counts = line.dropFirst("# branch.ab ".count).split(separator: " ")
                guard counts.count == 2, let ahead = Int(counts[0].dropFirst()), let behind = Int(counts[1].dropFirst()) else { continue }
                checkout.ahead = max(0, ahead); checkout.behind = max(0, behind)
                sawCounts = true
            } else if !line.hasPrefix("#") {
                checkout.changes += 1
            }
        }
        guard sawHead else { return nil }
        // git names the upstream but cannot count against a ref that is gone.
        checkout.upstreamGone = checkout.upstream != nil && !sawCounts
        return checkout
    }
}

/// Every checkout of one repository, fetched together.
struct ProjectRepository: Equatable {
    var id: String
    var name: String
    var checkouts: [ProjectCheckout]
    /// When anything last fetched this repository, from its FETCH_HEAD.
    var fetchedAt: Date?
    var fetchError: String?

    var attention: [ProjectCheckout] { checkouts.filter(\.needsAttention) }
    var behind: Int { checkouts.filter { $0.behind > 0 }.count }
}

enum ProjectDiscovery {
    static let maximumCheckouts = 160

    /// A root that is itself a checkout is one project. Otherwise its direct
    /// children are looked at, and the conventional `.worktrees` folder.
    /// Folders macOS guards with a privacy prompt. Merely looking inside one
    /// asks the person for access (again after every rebuild of this ad-hoc
    /// signed app), and projects rarely live there, so they are never scanned.
    static let privacyProtectedFolders = ["Downloads", "Desktop", "Pictures", "Movies", "Music", "Library/Mobile Documents"]

    static func isPrivacyProtected(_ path: String, home: String = NSHomeDirectory()) -> Bool {
        let standard = URL(fileURLWithPath: path).standardizedFileURL.path
        return privacyProtectedFolders.contains { folder in
            let guarded = URL(fileURLWithPath: home).appendingPathComponent(folder).standardizedFileURL.path
            return standard == guarded || standard.hasPrefix(guarded + "/")
        }
    }

    static func checkouts(under roots: [String]) -> [(path: String, name: String)] {
        let manager = FileManager.default
        var found: [(String, String)] = [], seen = Set<String>()
        func add(_ url: URL, name: String) {
            let path = url.standardizedFileURL.resolvingSymlinksInPath().path
            guard found.count < maximumCheckouts, manager.fileExists(atPath: path + "/.git"), seen.insert(path).inserted else { return }
            found.append((path, name))
        }
        for root in roots where !isPrivacyProtected(root) {
            let url = URL(fileURLWithPath: root, isDirectory: true)
            if manager.fileExists(atPath: url.appendingPathComponent(".git").path) { add(url, name: url.lastPathComponent); continue }
            for folder in ["", ".worktrees"] {
                let parent = folder.isEmpty ? url : url.appendingPathComponent(folder, isDirectory: true)
                guard let children = try? manager.contentsOfDirectory(atPath: parent.path) else { continue }
                for child in children.sorted() where !child.hasPrefix(".") {
                    add(parent.appendingPathComponent(child, isDirectory: true), name: folder.isEmpty ? child : "\(folder)/\(child)")
                }
            }
        }
        return found
    }

    /// The shared git directory, read from the checkout's own files so that
    /// grouping costs no process: a worktree's `.git` is a file that points
    /// into the repository it belongs to.
    static func repository(of checkout: String) -> String? {
        let dotGit = URL(fileURLWithPath: checkout).appendingPathComponent(".git")
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dotGit.path, isDirectory: &isDirectory) else { return nil }
        func canonical(_ url: URL) -> String { url.standardizedFileURL.resolvingSymlinksInPath().path }
        if isDirectory.boolValue { return canonical(dotGit) }
        guard let size = (try? dotGit.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= 4096,
              let text = try? String(contentsOf: dotGit, encoding: .utf8), text.hasPrefix("gitdir:") else { return nil }
        let target = text.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return nil }
        let gitDir = target.hasPrefix("/") ? URL(fileURLWithPath: target)
            : URL(fileURLWithPath: checkout, isDirectory: true).appendingPathComponent(target)
        // Worktrees name the shared directory in `commondir`; submodules have none.
        if let common = try? String(contentsOf: gitDir.appendingPathComponent("commondir"), encoding: .utf8) {
            let relative = common.trimmingCharacters(in: .whitespacesAndNewlines)
            if !relative.isEmpty {
                return canonical(relative.hasPrefix("/") ? URL(fileURLWithPath: relative) : gitDir.appendingPathComponent(relative))
            }
        }
        return canonical(gitDir)
    }

    static func repositoryName(for id: String) -> String {
        let url = URL(fileURLWithPath: id)
        return url.lastPathComponent == ".git" ? url.deletingLastPathComponent().lastPathComponent
            : url.deletingPathExtension().lastPathComponent
    }
}

/// Reads and fetches git checkouts through the system git. Blocking.
struct ProjectGit {
    static let git = "/usr/bin/git"
    var run: CommandRunner = { LocalCommand.run($0, $1, input: $2, timeout: $3) }

    func status(path: String, name: String) -> ProjectCheckout? {
        guard let repository = ProjectDiscovery.repository(of: path) else { return nil }
        let result = run(Self.git, ["-C", path, "status", "--porcelain=v2", "--branch"], nil, 30)
        guard result.succeeded else { return nil }
        return ProjectCheckout.parse(status: result.output, path: path, name: name, repository: repository)
    }

    /// Additive only: new commits and refs arrive; nothing local is moved,
    /// pruned or merged. Nil on success, otherwise a short reason.
    func fetch(path: String) -> String? {
        // A submodule that cannot be reached must not fail the project itself.
        let result = run(Self.git, ["-C", path, "fetch", "--quiet", "--no-recurse-submodules"], nil, 120)
        return result.succeeded ? nil : Self.reason(for: result)
    }

    /// Moves a clean branch that has no commits of its own up to its upstream.
    /// The status is read again first; anything else is refused.
    func fastForward(_ checkout: ProjectCheckout) -> String? {
        guard let fresh = status(path: checkout.path, name: checkout.name) else { return "读不到这个目录的状态" }
        guard fresh.branch == checkout.branch, fresh.canFastForward else { return "状态已经变了，没有快进" }
        let result = run(Self.git, ["-C", checkout.path, "merge", "--ff-only", "--quiet", "@{upstream}"], nil, 120)
        return result.succeeded ? nil : Self.reason(for: result)
    }

    static func reason(for result: CommandResult) -> String {
        if result.timedOut { return "超时" }
        let text = result.errorOutput.lowercased()
        if ["permission denied", "gssapi", "authentication failed", "kerberos"].contains(where: text.contains) {
            return "认证失败：在终端运行 kinit 后再试"
        }
        if ["could not resolve host", "network is unreachable", "connection timed out", "operation timed out",
            "connection refused"].contains(where: text.contains) { return "连不上远端" }
        // git's first fatal line names the cause; what follows is general advice.
        let lines = result.errorOutput.split(whereSeparator: \.isNewline).map(String.init)
        let line = lines.first { $0.hasPrefix("fatal:") || $0.hasPrefix("error:") } ?? lines.last ?? "git 退出码 \(result.status)"
        return String(line.prefix(120))
    }
}

/// Keeps the list of projects and runs scans, fetches and fast-forwards off
/// the main thread, one operation at a time. `onChange` fires on main.
final class ProjectSyncController {
    enum Activity: Equatable {
        case idle
        case scanning
        case fetching(done: Int, total: Int)
        case fastForwarding(String)
    }
    private(set) var repositories: [ProjectRepository] = []
    private(set) var activity: Activity = .idle
    private(set) var scannedAt: Date?
    /// The outcome of the last thing the person asked for.
    private(set) var message: String?
    var onChange: (() -> Void)?

    private let roots: () -> [String]
    private let git: ProjectGit
    private let queue = DispatchQueue(label: "virtual-workplace.projects", qos: .utility)
    private let workers = DispatchQueue(label: "virtual-workplace.projects.git", qos: .utility, attributes: .concurrent)

    /// `roots` is called on a background queue.
    init(roots: @escaping () -> [String], git: ProjectGit = ProjectGit()) {
        self.roots = roots
        self.git = git
    }

    var checkoutCount: Int { repositories.reduce(0) { $0 + $1.checkouts.count } }
    var attentionCount: Int { repositories.reduce(0) { $0 + $1.attention.count } }
    var behindCount: Int { repositories.reduce(0) { $0 + $1.behind } }
    var isBusy: Bool { activity != .idle }
    /// A failed fetch stays on its repository until the next fetch replaces it.
    private var fetchErrors: [String: String] {
        Dictionary(repositories.compactMap { repository in repository.fetchError.map { (repository.id, $0) } },
                   uniquingKeysWith: { first, _ in first })
    }

    static func headline(repositories: [ProjectRepository], scanned: Bool) -> String {
        guard scanned else { return "还没有看过项目" }
        let checkouts = repositories.reduce(0) { $0 + $1.checkouts.count }
        guard checkouts > 0 else { return "没有找到 git 项目" }
        let behind = repositories.reduce(0) { $0 + $1.behind }
        let dirty = repositories.reduce(0) { $0 + $1.checkouts.filter { $0.changes > 0 }.count }
        var parts = ["\(repositories.count) 个仓库 · \(checkouts) 个工作区"]
        if behind > 0 { parts.append("\(behind) 个落后远端") }
        if dirty > 0 { parts.append("\(dirty) 个有未提交改动") }
        return parts.joined(separator: " · ")
    }
    var headline: String { Self.headline(repositories: repositories, scanned: scannedAt != nil) }

    /// Reads every checkout's status. Skipped while busy, and when the last
    /// scan is fresher than `maximumAge`.
    func refresh(maximumAge: TimeInterval = 0) {
        guard !isBusy else { return }
        if let scannedAt, Date().timeIntervalSince(scannedAt) < maximumAge { return }
        let kept = message, previous = fetchErrors
        begin(.scanning)
        queue.async { [self] in
            finish(scan(errors: previous), message: kept)
        }
    }

    /// Fetches every repository once, then reads the statuses again.
    func syncAll() {
        guard !isBusy else { return }
        begin(.fetching(done: 0, total: max(1, repositories.count)))
        queue.async { [self] in
            let found = ProjectDiscovery.checkouts(under: roots())
            var first: [String: String] = [:], order: [String] = []
            for checkout in found {
                guard let repository = ProjectDiscovery.repository(of: checkout.path), first[repository] == nil else { continue }
                first[repository] = checkout.path
                order.append(repository)
            }
            publish(.fetching(done: 0, total: order.count))
            let lock = NSLock()
            var errors: [String: String] = [:], done = 0
            parallel(order, limit: 3) { [self] repository in
                let error = git.fetch(path: first[repository]!)
                lock.lock()
                if let error { errors[repository] = error }
                done += 1
                let progress = done
                lock.unlock()
                publish(.fetching(done: progress, total: order.count))
            }
            let scanned = scan(errors: errors)
            let failed = errors.count
            finish(scanned, message: order.isEmpty ? "没有找到 git 项目"
                : failed == 0 ? "已拉取 \(order.count) 个仓库" : "已拉取 \(order.count - failed) 个仓库，\(failed) 个失败")
        }
    }

    func fastForward(_ checkout: ProjectCheckout) {
        guard !isBusy else { return }
        let previous = fetchErrors
        begin(.fastForwarding(checkout.name))
        queue.async { [self] in
            let error = git.fastForward(checkout)
            let scanned = scan(errors: previous)
            finish(scanned, message: error.map { "\(checkout.name)：\($0)" } ?? "\(checkout.name) 已快进到 \(checkout.upstream ?? "上游")")
        }
    }

    /// Fast-forwards every checkout that can lose nothing by it.
    func fastForwardAll() {
        guard !isBusy else { return }
        let ready = repositories.flatMap(\.checkouts).filter(\.canFastForward)
        guard !ready.isEmpty else { return }
        let previous = fetchErrors
        begin(.fastForwarding("\(ready.count) 个工作区"))
        queue.async { [self] in
            var failed = 0
            // One at a time: worktrees of a repository share its object store.
            for checkout in ready where git.fastForward(checkout) != nil { failed += 1 }
            let scanned = scan(errors: previous)
            finish(scanned, message: failed == 0 ? "已快进 \(ready.count) 个工作区" : "已快进 \(ready.count - failed) 个，\(failed) 个没有动")
        }
    }

    private func scan(errors: [String: String]) -> [ProjectRepository] {
        let found = ProjectDiscovery.checkouts(under: roots())
        let lock = NSLock()
        var statuses: [ProjectCheckout] = []
        parallel(found.map { $0 }, limit: 6) { [self] entry in
            guard let status = git.status(path: entry.path, name: entry.name) else { return }
            lock.lock(); statuses.append(status); lock.unlock()
        }
        let grouped = Dictionary(grouping: statuses, by: \.repository)
        return grouped.map { id, checkouts in
            let fetched = (try? FileManager.default.attributesOfItem(atPath: id + "/FETCH_HEAD"))?[.modificationDate] as? Date
            return ProjectRepository(id: id, name: ProjectDiscovery.repositoryName(for: id),
                checkouts: checkouts.sorted {
                    if $0.needsAttention != $1.needsAttention { return $0.needsAttention }
                    if $0.behind != $1.behind { return $0.behind > $1.behind }
                    return $0.name.localizedStandardCompare($1.name) == .orderedAscending
                }, fetchedAt: fetched, fetchError: errors[id])
        }.sorted {
            if ($0.attention.isEmpty) != ($1.attention.isEmpty) { return !$0.attention.isEmpty }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    private func parallel<T>(_ items: [T], limit: Int, _ body: @escaping (T) -> Void) {
        let slots = DispatchSemaphore(value: limit), group = DispatchGroup()
        for item in items {
            slots.wait()
            group.enter()
            workers.async { body(item); slots.signal(); group.leave() }
        }
        group.wait()
    }

    private func begin(_ next: Activity) {
        activity = next
        onChange?()
    }
    private func publish(_ next: Activity) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isBusy else { return }
            self.activity = next
            self.onChange?()
        }
    }
    private func finish(_ scanned: [ProjectRepository], message: String?) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.repositories = scanned
            self.scannedAt = Date()
            self.message = message
            self.activity = .idle
            self.onChange?()
        }
    }
}
