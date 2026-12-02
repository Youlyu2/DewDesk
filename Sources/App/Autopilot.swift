import AppKit

/// 自主工作: a task board that a headless Claude works through on its own
/// while the remaining usage stays above a threshold the person picks.
///
/// The app owns the on/off switch, the threshold, starting the runner script
/// while the switch is on, and offering it the person's open to-dos so nobody
/// has to type a goal in. All the work, and the rules that
/// keep it inside a git worktree copy and away from anything shared or in
/// production, live in `integrations/autopilot/dewdesk_autopilot.py`.
struct AutopilotTask: Equatable {
    struct Confirmation: Equatable {
        let id: String
        let command: String
        let reason: String
        let state: String
        var isPending: Bool { state == "pending" }
        /// Something to answer, not a command to let through.
        var isQuestion: Bool { command.isEmpty }
        /// What the person is asked to allow or decide, in one line.
        var summary: String { command.isEmpty ? reason : command }
    }

    let id: String
    var title: String
    var detail = ""
    var repo = ""
    var status = "queued"
    var rounds = 0
    var cost = 0.0
    var summary: String?
    var lastResult: String?
    var report: String?
    var worktree: String?
    var branch: String?
    /// The project (a Claude sidebar group id) the task belongs to, and the
    /// session that coordinates it. Optional labels: the runner stores them
    /// and never acts on them.
    var project: String?
    var parentSession: String?
    /// The person's to-do this task was taken from, when nobody typed it in.
    var sourceNote: String?
    /// A folder holding several repositories. Set while `repo` is still empty:
    /// the task's first step is choosing which of them it belongs to.
    var workspace: String?
    var confirmations: [Confirmation] = []

    var pending: [Confirmation] { confirmations.filter(\.isPending) }
    var isOpen: Bool { status != "accepted" }
    var canPause: Bool { ["queued", "working", "running"].contains(status) }
    var canResume: Bool { ["paused", "blocked", "failed", "review"].contains(status) }

    static let statusLabels = [
        "queued": "排队中", "working": "推进中", "running": "正在做", "needs_confirmation": "待你确认",
        "review": "待验收", "blocked": "卡住了", "failed": "失败", "paused": "已暂停", "accepted": "已验收",
    ]
    var statusLabel: String { Self.statusLabels[status] ?? status }
    var repoName: String {
        if !repo.isEmpty { return URL(fileURLWithPath: repo).lastPathComponent }
        return workspace.map { "\(URL(fileURLWithPath: $0).lastPathComponent)（待选仓库）" } ?? "待选仓库"
    }
}

struct AutopilotBoard: Equatable {
    static let thresholds = [10, 20, 30, 40, 50, 60, 70, 80, 90]
    static let defaultThreshold = 50
    /// A usage reading older than this is not trusted (the runner agrees).
    static let usageMaximumAge: TimeInterval = 30 * 60

    var enabled = false
    var threshold = AutopilotBoard.defaultThreshold
    var tasks: [AutopilotTask] = []
    /// Percent of each window already used, when a fresh reading exists.
    var fiveHourUsed: Int?
    var sevenDayUsed: Int?
    var remaining: Int?
    var usageAt: Date?
    var runnerAlive = false
    var runnerState: String?
    var runnerMessage: String?

    /// A to-do Claude looked at and gave back: not work it can do in a copy.
    struct ReturnedTodo: Equatable {
        let note: String
        let title: String
        let reason: String
        var report: String?
    }
    /// The runner holds at most this many to-dos it has not finished with.
    static let intakeAhead = 2
    /// Take the person's open to-dos onto the board without being asked.
    var autoIntake = true
    /// Every to-do ever taken. One is never taken twice, whatever became of it.
    var takenNotes: Set<String> = []
    /// To-dos whose task is over: accepted, taken back by the person, or given back.
    var releasedNotes: Set<String> = []
    var returned: [ReturnedTodo] = []

    /// To-dos an open task on the board stands for.
    var heldNotes: Set<String> { Set(openTasks.compactMap(\.sourceNote)) }
    var intakeInHand: Int { tasks.filter { $0.sourceNote != nil && $0.canPause }.count }

    var openTasks: [AutopilotTask] { tasks.filter(\.isOpen) }
    var pendingConfirmations: Int { openTasks.reduce(0) { $0 + $1.pending.count } }
    var awaitingReview: Int { openTasks.filter { $0.status == "review" }.count }

    var menuTitle: String {
        if pendingConfirmations > 0 { return "自主工作（\(pendingConfirmations) 个待确认）" }
        if awaitingReview > 0 { return "自主工作（\(awaitingReview) 个待验收）" }
        return enabled ? "自主工作（开）" : "自主工作"
    }

    var usageLine: String {
        guard let remaining else { return "剩余用量：还没有读数（开工前会自动读取）" }
        var parts: [String] = []
        if let fiveHourUsed { parts.append("5 小时已用 \(fiveHourUsed)%") }
        if let sevenDayUsed { parts.append("7 天已用 \(sevenDayUsed)%") }
        return "剩余用量 \(remaining)%" + (parts.isEmpty ? "" : "（\(parts.joined(separator: " · "))）")
    }

    var statusLine: String {
        if !enabled { return "已关闭：不会自己开工" }
        if !runnerAlive { return "已开启，正在启动…" }
        return runnerMessage ?? "已开启"
    }

    var emptyLine: String {
        enabled && autoIntake ? "看板是空的：没有可以自动接手的待办" : "看板是空的，先加一个任务"
    }
}

/// Reads the runner's files and writes the settings the app owns.
struct AutopilotStore {
    let directory: URL
    private static let maximumFileSize = 8 * 1024 * 1024

    private func object(_ name: String) -> [String: Any]? {
        let url = directory.appendingPathComponent(name)
        guard let data = try? Data(contentsOf: url), data.count <= Self.maximumFileSize else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    func read(now: Date = Date()) -> AutopilotBoard {
        var board = AutopilotBoard()
        if let config = object("config.json") {
            board.enabled = config["enabled"] as? Bool ?? false
            if let value = (config["min_remaining_percent"] as? NSNumber)?.intValue,
               AutopilotBoard.thresholds.contains(value) { board.threshold = value }
            board.autoIntake = config["auto_intake"] as? Bool ?? true
        }
        if let ledger = object("intake.json")?["notes"] as? [String: Any] {
            board.takenNotes = Set(ledger.keys)
            board.releasedNotes = Set(ledger.compactMap { note, value in
                ["done", "returned", "declined"].contains((value as? [String: Any])?["state"] as? String ?? "") ? note : nil
            })
            board.returned = ledger.compactMap { note, value -> (String, AutopilotBoard.ReturnedTodo)? in
                guard let entry = value as? [String: Any], entry["state"] as? String == "declined" else { return nil }
                return (entry["at"] as? String ?? "", .init(note: note, title: String((entry["title"] as? String ?? note).prefix(120)),
                                                             reason: String((entry["reason"] as? String ?? "").prefix(400)),
                                                             report: entry["report"] as? String))
            }.sorted { $0.0 != $1.0 ? $0.0 > $1.0 : $0.1.note < $1.1.note }.prefix(20).map(\.1)
        }
        if let raw = object("tasks.json")?["tasks"] as? [[String: Any]] {
            board.tasks = raw.compactMap(Self.task)
        }
        if let usage = object("usage.json"), let observed = (usage["observed_at"] as? NSNumber)?.doubleValue,
           now.timeIntervalSince1970 - observed <= AutopilotBoard.usageMaximumAge {
            board.usageAt = Date(timeIntervalSince1970: observed)
            func used(_ key: String) -> Int? {
                guard let window = usage[key] as? [String: Any],
                      let value = (window["utilization"] as? NSNumber)?.doubleValue else { return nil }
                // A window that has reset since the reading is available again.
                if let resets = (window["resets_at"] as? NSNumber)?.doubleValue, resets <= now.timeIntervalSince1970 { return nil }
                return min(100, max(0, Int((value * 100).rounded())))
            }
            board.fiveHourUsed = used("five_hour")
            board.sevenDayUsed = used("seven_day")
            let status = usage["status"] as? String
            if let status, !["allowed", "allowed_warning"].contains(status) {
                board.remaining = 0
            } else if let worst = [board.fiveHourUsed, board.sevenDayUsed].compactMap({ $0 }).max() {
                board.remaining = 100 - worst
            }
        }
        if let status = object("status.json") {
            if let beat = (status["heartbeat"] as? NSNumber)?.doubleValue {
                // A round only refreshes the heartbeat every few seconds; probing can take a minute or two.
                board.runnerAlive = now.timeIntervalSince1970 - beat < 5 * 60 && (status["state"] as? String) != "off"
            }
            board.runnerState = status["state"] as? String
            board.runnerMessage = (status["message"] as? String).map { String($0.prefix(80)) }
        }
        return board
    }

    private static func task(_ raw: [String: Any]) -> AutopilotTask? {
        guard let id = raw["id"] as? String, !id.isEmpty, id.count <= 80,
              let title = raw["title"] as? String else { return nil }
        var task = AutopilotTask(id: id, title: String(title.prefix(120)))
        task.detail = raw["detail"] as? String ?? ""
        task.repo = raw["repo"] as? String ?? ""
        task.status = raw["status"] as? String ?? "queued"
        task.rounds = (raw["rounds"] as? NSNumber)?.intValue ?? 0
        task.cost = (raw["cost_usd"] as? NSNumber)?.doubleValue ?? 0
        task.summary = raw["last_summary"] as? String
        task.lastResult = raw["last_result"] as? String
        task.report = raw["report"] as? String
        task.worktree = raw["worktree"] as? String
        task.branch = raw["branch"] as? String
        task.project = (raw["project"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        task.parentSession = (raw["parent_session"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        task.sourceNote = (raw["source_note"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        task.workspace = (raw["workspace"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        task.confirmations = (raw["confirmations"] as? [[String: Any]] ?? []).compactMap { entry in
            guard let id = entry["id"] as? String, let state = entry["state"] as? String else { return nil }
            return .init(id: id, command: entry["command"] as? String ?? "", reason: entry["reason"] as? String ?? "", state: state)
        }
        return task
    }

    func setEnabled(_ enabled: Bool) throws { try update { $0["enabled"] = enabled } }
    func setAutoIntake(_ enabled: Bool) throws { try update { $0["auto_intake"] = enabled } }
    func setThreshold(_ percent: Int) throws {
        guard AutopilotBoard.thresholds.contains(percent) else { return }
        try update { $0["min_remaining_percent"] = percent }
    }

    private func update(_ change: (inout [String: Any]) -> Void) throws {
        var config = object("config.json") ?? [:]
        change(&config)
        let data = try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys])
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: directory.appendingPathComponent("config.json"), options: .atomic)
    }
}

/// Turns the person's open to-dos into what the runner's `intake` command takes.
enum AutopilotIntake {
    /// A to-do filed under a project, with what the project knows about where its work happens.
    struct Todo: Equatable {
        var id: String
        var text: String
        var priority = 1
        var project: String
        var folder: String?
        var parentSession: String?
        /// Where work on it already happens: a conversation, or `autopilot`.
        var session: String?
    }

    struct Offer: Equatable {
        var note: String
        var title: String
        var detail: String
        /// The project's folder, and its repository when that is certain. When
        /// it is not (a folder holding several), the runner chooses one first.
        var folder: String
        var repo: String?
        var priority: Int
        var project: String
        var parentSession: String?

        var json: [String: Any] {
            var object: [String: Any] = ["note": note, "title": title, "detail": detail, "folder": folder,
                                         "priority": priority, "project": project]
            if let repo { object["repo"] = repo }
            if let parentSession { object["parent_session"] = parentSession }
            return object
        }
    }

    /// The repository behind a project folder, or nil when that is a guess:
    /// the folder itself, a folder inside a checkout (the runner finds the
    /// root), or the only checkout the folder holds.
    static func repository(for folder: String?, checkouts: [String], isRepository: (String) -> Bool) -> String? {
        guard var folder, folder.hasPrefix("/") else { return nil }
        while folder.count > 1, folder.hasSuffix("/") { folder.removeLast() }
        if checkouts.contains(folder) || isRepository(folder) { return folder }
        if checkouts.contains(where: { folder.hasPrefix($0 + "/") }) { return folder }
        let inside = checkouts.filter { $0.hasPrefix(folder + "/") }
        return inside.count == 1 ? inside[0] : nil
    }

    /// What to offer, in the order given. Skipped: to-dos already started or
    /// taken once, the app's own notices, and projects without a folder.
    static func offers(todos: [Todo], taken: Set<String>, checkouts: [String], isRepository: (String) -> Bool) -> [Offer] {
        todos.compactMap { todo in
            guard todo.session == nil, !todo.id.hasPrefix("auto-"), !todo.id.hasPrefix("project-"), !taken.contains(todo.id),
                  var folder = todo.folder, folder.hasPrefix("/") else { return nil }
            while folder.count > 1, folder.hasSuffix("/") { folder.removeLast() }
            let repo = repository(for: folder, checkouts: checkouts, isRepository: isRepository)
            let lines = todo.text.trimmingCharacters(in: .whitespacesAndNewlines)
                .split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            let title = String((lines.first ?? "").trimmingCharacters(in: .whitespaces).prefix(120))
            guard !title.isEmpty else { return nil }
            return Offer(note: todo.id, title: title,
                         detail: lines.count > 1 ? lines[1].trimmingCharacters(in: .whitespacesAndNewlines) : "",
                         folder: folder, repo: repo, priority: min(2, max(0, todo.priority)), project: todo.project,
                         parentSession: todo.parentSession)
        }
    }
}

extension AutopilotIntake {
    /// The mark a to-do carries while 自主工作 works on it.
    static let marker = "autopilot"

    /// Which to-dos should gain or lose that mark, so that it is on exactly
    /// while an open task stands for the to-do. A to-do the board never knew
    /// (handed over before this existed) keeps whatever it has.
    static func markers(notes: [(id: String, session: String?)], board: AutopilotBoard) -> (mark: [String], clear: [String]) {
        let held = board.heldNotes
        return (notes.filter { $0.session == nil && held.contains($0.id) }.map(\.id),
                notes.filter { $0.session == marker && board.releasedNotes.contains($0.id) && !held.contains($0.id) }.map(\.id))
    }
}

/// Keeps the board current, starts the runner while the switch is on, and
/// sends every change to the board through the runner script, which holds the
/// lock the running round also uses.
final class AutopilotController {
    static let python = "/usr/bin/python3"
    let store: AutopilotStore
    private(set) var board = AutopilotBoard()
    private(set) var message: String?
    var onChange: (() -> Void)?

    private let bundledScript: URL?
    private let run: CommandRunner
    private let startsRunner: Bool
    private var runner: Process?
    private var timer: Timer?
    private let queue = DispatchQueue(label: "dewdesk.autopilot", qos: .utility)
    private var intakeBusy = false
    /// An offer that took nothing is not repeated at once: the board is
    /// republished after every call, which would start the next one.
    private var intakeNotBefore = Date.distantPast
    /// To-dos the runner refused (no repository it can copy): not offered again until relaunch.
    private var intakeRefused: Set<String> = []

    /// The copy of the script that runs. It sits next to the board, outside
    /// the app bundle, so the hook command a round is started with stays
    /// valid when the app is rebuilt or moved.
    var scriptURL: URL { store.directory.appendingPathComponent("bin/dewdesk_autopilot.py") }
    var reportsURL: URL { store.directory.appendingPathComponent("reports", isDirectory: true) }

    init(directory: URL, bundledScript: URL? = Bundle.main.resourceURL?.appendingPathComponent("Autopilot/dewdesk_autopilot.py"),
         startsRunner: Bool = true, run: @escaping CommandRunner = { LocalCommand.run($0, $1, input: $2, timeout: $3) }) {
        store = AutopilotStore(directory: directory)
        self.bundledScript = bundledScript
        self.startsRunner = startsRunner
        self.run = run
    }

    func start() {
        refresh()
        let timer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in self?.refresh() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        runner?.terminate()
        runner = nil
    }

    func refresh() {
        let latest = store.read()
        if latest.enabled { ensureRunner() }
        guard latest != board else { return }
        board = latest
        onChange?()
    }

    func setEnabled(_ enabled: Bool) {
        do { try store.setEnabled(enabled); message = nil } catch { message = "保存开关失败：\(error.localizedDescription)" }
        refreshNow()
    }

    func setThreshold(_ percent: Int) {
        do { try store.setThreshold(percent); message = nil } catch { message = "保存比例失败：\(error.localizedDescription)" }
        refreshNow()
    }

    func setAutoIntake(_ enabled: Bool) {
        do { try store.setAutoIntake(enabled); message = nil } catch { message = "保存开关失败：\(error.localizedDescription)" }
        intakeNotBefore = .distantPast
        refreshNow()
    }

    /// Offers the person's open to-dos to the board, best first. Safe to call
    /// on every refresh: the script only runs when both switches are on, the
    /// runner has room, and there is something it has not seen.
    func intake(_ todos: [AutopilotIntake.Todo], checkouts: [String], now: Date = Date(),
                isRepository: (String) -> Bool = { FileManager.default.fileExists(atPath: $0 + "/.git") }) {
        guard board.enabled, board.autoIntake, !intakeBusy, now >= intakeNotBefore,
              board.intakeInHand < AutopilotBoard.intakeAhead else { return }
        let offers = AutopilotIntake.offers(todos: todos, taken: board.takenNotes.union(intakeRefused),
                                            checkouts: checkouts, isRepository: isRepository)
        guard !offers.isEmpty, installScript(),
              let input = try? JSONSerialization.data(withJSONObject: offers.prefix(20).map(\.json)) else { return }
        intakeBusy = true
        let full = [scriptURL.path, "--state-dir", store.directory.path, "intake"]
        queue.async { [run] in
            let result = run(Self.python, full, input, 60)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.intakeBusy = false
                let reply = result.succeeded
                    ? (try? JSONSerialization.jsonObject(with: Data(result.output.utf8))) as? [String: Any] : nil
                let added = (reply?["added"] as? [Any])?.count ?? 0
                for refusal in reply?["refused"] as? [[String: Any]] ?? [] {
                    if let note = refusal["note"] as? String { self.intakeRefused.insert(note) }
                }
                if reply == nil {
                    let reason = (result.errorOutput.isEmpty ? result.output : result.errorOutput)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    self.message = "自动接手待办失败：\(reason.suffix(160))"
                    self.intakeNotBefore = now.addingTimeInterval(300)
                } else if added == 0 {
                    self.intakeNotBefore = now.addingTimeInterval(60)
                }
                self.refreshNow()
            }
        }
    }

    private func refreshNow() {
        board = store.read()
        if board.enabled { ensureRunner() }
        onChange?()
    }

    func addTask(title: String, repository: String, detail: String, project: String? = nil, parentSession: String? = nil,
                 sourceNote: String? = nil) {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let repository = repository.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, !repository.isEmpty else {
            message = "任务需要一个标题和一个仓库文件夹"
            onChange?()
            return
        }
        var arguments = ["add", "--title", title, "--repo", repository, "--detail", detail]
        if let project, !project.isEmpty { arguments += ["--project", project] }
        if let parentSession, !parentSession.isEmpty { arguments += ["--parent-session", parentSession] }
        if let sourceNote, !sourceNote.isEmpty { arguments += ["--source-note", sourceNote] }
        command(arguments, failure: "添加失败")
    }

    /// Files a task under a project and its coordinating session; nil clears a link.
    func link(_ task: AutopilotTask, project: String?, parentSession: String?) {
        command(["update", task.id, "link", "--project", project ?? "", "--parent-session", parentSession ?? ""],
                failure: "归入项目失败")
    }

    /// pause / resume / retry / accept / remove
    func act(_ action: String, on task: AutopilotTask) {
        command(["update", task.id, action], failure: "操作失败")
    }

    func note(_ text: String, on task: AutopilotTask) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        command(["update", task.id, "note", "--text", text], failure: "补充说明失败")
    }

    func decide(_ confirmation: AutopilotTask.Confirmation, of task: AutopilotTask, approve: Bool) {
        command([approve ? "approve" : "deny", task.id, confirmation.id], failure: "保存决定失败")
    }

    private func command(_ arguments: [String], failure: String) {
        guard installScript() else {
            message = "找不到自主工作脚本，请重新安装 Dewdesk"
            onChange?()
            return
        }
        let full = [scriptURL.path, "--state-dir", store.directory.path] + arguments
        queue.async { [run] in
            let result = run(Self.python, full, nil, 60)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let reason = (result.errorOutput.isEmpty ? result.output : result.errorOutput)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                self.message = result.succeeded ? nil : "\(failure)：\(reason.suffix(160))"
                self.refreshNow()
            }
        }
    }

    /// Copies the bundled script next to the board when it is missing or differs.
    @discardableResult
    private func installScript() -> Bool {
        let manager = FileManager.default
        guard let bundledScript, let wanted = try? Data(contentsOf: bundledScript) else {
            return manager.fileExists(atPath: scriptURL.path)
        }
        if (try? Data(contentsOf: scriptURL)) == wanted { return true }
        do {
            try manager.createDirectory(at: scriptURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try wanted.write(to: scriptURL, options: .atomic)
            return true
        } catch { return false }
    }

    private func ensureRunner() {
        guard startsRunner, runner?.isRunning != true, installScript() else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Self.python)
        process.arguments = [scriptURL.path, "--state-dir", store.directory.path, "run",
                             "--parent-pid", String(ProcessInfo.processInfo.processIdentifier)]
        process.standardInput = FileHandle.nullDevice
        let log = store.directory.appendingPathComponent("runner.log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        if let handle = try? FileHandle(forWritingTo: log) {
            handle.truncateFile(atOffset: 0)
            process.standardOutput = handle
            process.standardError = handle
        }
        do { try process.run(); runner = process } catch { message = "启动自主工作失败：\(error.localizedDescription)" }
    }
}

/// The 自主工作 submenu, shared by the menu bar and the status item.
final class AutopilotMenus: NSObject, NSMenuDelegate {
    static let maximumTaskRows = 8
    let controller: AutopilotController
    var onShowBoard: (() -> Void)?
    var onOpenReports: (() -> Void)?
    private var roots: [NSMenuItem] = []

    init(controller: AutopilotController) { self.controller = controller }

    func makeItem() -> NSMenuItem {
        let root = NSMenuItem(title: controller.board.menuTitle, action: nil, keyEquivalent: "")
        let menu = NSMenu(title: "自主工作")
        menu.autoenablesItems = false
        menu.delegate = self
        root.submenu = menu
        roots.append(root)
        populate(menu)
        return root
    }

    func refresh() {
        let title = controller.board.menuTitle
        for root in roots {
            if root.title != title { root.title = title }
            if let menu = root.submenu { populate(menu) }
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        controller.refresh()
        populate(menu)
    }

    private func info(_ title: String, in menu: NSMenu, tip: String? = nil) {
        let item = menu.addItem(withTitle: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        item.toolTip = tip
    }

    func populate(_ menu: NSMenu) {
        let board = controller.board
        menu.removeAllItems()
        info(board.statusLine, in: menu)
        info(board.usageLine, in: menu)
        if let message = controller.message { info(message, in: menu) }
        menu.addItem(.separator())
        let toggle = menu.addItem(withTitle: "开启自主工作", action: #selector(toggle(_:)), keyEquivalent: "")
        toggle.target = self
        toggle.state = board.enabled ? .on : .off
        toggle.toolTip = "开启后，剩余用量高于下面的比例时，Claude 会在副本里自己推进看板上的任务并写汇报。"
        let thresholdItem = menu.addItem(withTitle: "剩余用量高于 \(board.threshold)% 才开工", action: nil, keyEquivalent: "")
        let thresholds = NSMenu(title: thresholdItem.title)
        thresholds.autoenablesItems = false
        for percent in AutopilotBoard.thresholds {
            let entry = thresholds.addItem(withTitle: "\(percent)%", action: #selector(chooseThreshold(_:)), keyEquivalent: "")
            entry.target = self
            entry.representedObject = percent
            entry.state = percent == board.threshold ? .on : .off
        }
        thresholdItem.submenu = thresholds
        let intake = menu.addItem(withTitle: "自动接手待办", action: #selector(toggleIntake(_:)), keyEquivalent: "")
        intake.target = self
        intake.state = board.autoIntake ? .on : .off
        intake.toolTip = "开着时，归到某个项目下的待办会自己进看板，一次最多拿两条。项目目录里有好几个仓库时，先只读地判断该在哪个仓库做；不适合靠改代码推进的会原样退回。"
        let waiting = board.openTasks.flatMap { task in task.pending.map { (task, $0) } }
        if !waiting.isEmpty {
            menu.addItem(.separator())
            info("需要你确认（批准前不会执行）：", in: menu)
            for (task, confirmation) in waiting.prefix(Self.maximumTaskRows) {
                let item = menu.addItem(withTitle: "\(task.title)：\(confirmation.summary.prefix(48))", action: nil, keyEquivalent: "")
                item.toolTip = "\(confirmation.summary)\n\(confirmation.reason)"
                let choices = NSMenu(title: item.title)
                choices.autoenablesItems = false
                for (title, approve) in confirmation.isQuestion ? [("同意它的建议", true), ("不同意", false)] : [("批准这一条", true), ("拒绝", false)] {
                    let choice = choices.addItem(withTitle: title, action: #selector(decide(_:)), keyEquivalent: "")
                    choice.target = self
                    choice.representedObject = [task.id, confirmation.id, approve ? "approve" : "deny"]
                }
                item.submenu = choices
            }
        }
        let open = board.openTasks
        menu.addItem(.separator())
        if open.isEmpty { info(board.emptyLine, in: menu) }
        for task in open.prefix(Self.maximumTaskRows) {
            info("\(task.title) · \(task.statusLabel)" + (task.rounds > 0 ? " · \(task.rounds) 轮" : ""), in: menu,
                 tip: [task.summary, task.lastResult, task.repo].compactMap { $0 }.joined(separator: "\n"))
        }
        if open.count > Self.maximumTaskRows { info("还有 \(open.count - Self.maximumTaskRows) 个，见任务板", in: menu) }
        if !board.returned.isEmpty {
            menu.addItem(.separator())
            info("已退回 \(board.returned.count) 条待办（不适合在副本里做）：", in: menu)
            for todo in board.returned.prefix(5) { info("\(todo.title)", in: menu, tip: todo.reason) }
        }
        menu.addItem(.separator())
        let panel = menu.addItem(withTitle: "打开任务板…", action: #selector(showBoard), keyEquivalent: "5")
        panel.target = self
        let reports = menu.addItem(withTitle: "打开汇报文件夹", action: #selector(openReports), keyEquivalent: "")
        reports.target = self
    }

    @objc private func toggle(_ sender: NSMenuItem) { controller.setEnabled(sender.state != .on) }
    @objc private func toggleIntake(_ sender: NSMenuItem) { controller.setAutoIntake(sender.state != .on) }
    @objc private func chooseThreshold(_ sender: NSMenuItem) {
        guard let percent = sender.representedObject as? Int else { return }
        controller.setThreshold(percent)
    }
    @objc private func decide(_ sender: NSMenuItem) {
        guard let parts = sender.representedObject as? [String], parts.count == 3,
              let task = controller.board.tasks.first(where: { $0.id == parts[0] }),
              let confirmation = task.confirmations.first(where: { $0.id == parts[1] }) else { return }
        controller.decide(confirmation, of: task, approve: parts[2] == "approve")
    }
    @objc private func showBoard() { onShowBoard?() }
    @objc private func openReports() { onOpenReports?() }
}

private final class AutopilotButton: NSButton {
    var handler: (() -> Void)?
    convenience init(_ title: String, identifier: String, handler: @escaping () -> Void) {
        self.init(title: title, target: nil, action: nil)
        self.identifier = NSUserInterfaceItemIdentifier(identifier)
        self.handler = handler
        bezelStyle = .rounded
        controlSize = .small
        font = .systemFont(ofSize: 11, weight: .medium)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        target = self
        action = #selector(invoke)
    }
    @objc private func invoke() { handler?() }
}

private final class AutopilotRows: NSStackView {
    override var isFlipped: Bool { true }
}

/// The task board: the switch, the usage threshold, a form for new tasks, and
/// every task with its latest report line and anything waiting for a decision.
final class AutopilotPanelController: NSWindowController {
    var onToggle: ((Bool) -> Void)?
    var onThreshold: ((Int) -> Void)?
    var onAutoIntake: ((Bool) -> Void)?
    var onAdd: ((_ title: String, _ repository: String, _ detail: String) -> Void)?
    var onAction: ((_ action: String, AutopilotTask) -> Void)?
    var onNote: ((String, AutopilotTask) -> Void)?
    var onDecide: ((AutopilotTask.Confirmation, AutopilotTask, Bool) -> Void)?
    var onOpen: ((URL) -> Void)?
    /// Folders offered in the repository menu (the projects the app already knows).
    var repositories: () -> [String] = { [] }
    /// Tests answer the note prompt here instead of through a sheet.
    var askNote: ((AutopilotTask, @escaping (String) -> Void) -> Void)?

    private var enableBox: NSButton!
    private var intakeBox: NSButton!
    private var thresholdPopup: NSPopUpButton!
    private let status = NSTextField(labelWithString: "")
    private let usage = NSTextField(labelWithString: "")
    private let titleField = NSTextField()
    private let repositoryField = NSComboBox()
    private let detailField = NSTextField()
    private let rows = AutopilotRows()
    private struct Rendered: Equatable {
        var tasks: [AutopilotTask]
        var returned: [AutopilotBoard.ReturnedTodo]
        var empty: String
    }
    private var rendered: Rendered?

    private static let ink = NSColor(srgbRed: 0.10, green: 0.10, blue: 0.10, alpha: 1)
    private static let muted = NSColor(srgbRed: 0.533, green: 0.533, blue: 0.533, alpha: 1)
    private static let blue = NSColor(srgbRed: 0.055, green: 0.545, blue: 0.878, alpha: 1)
    private static let red = NSColor(srgbRed: 0.969, green: 0.298, blue: 0.192, alpha: 1)
    private static let green = NSColor(srgbRed: 0.18, green: 0.68, blue: 0.29, alpha: 1)

    init() {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 720, height: 680),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "自主工作 · 任务板"
        window.contentMinSize = NSSize(width: 600, height: 420)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.backgroundColor = NSColor(srgbRed: 0.949, green: 0.973, blue: 0.992, alpha: 1)
        window.center()
        buildInterface(in: window)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func update(board: AutopilotBoard, message: String?) {
        enableBox.state = board.enabled ? .on : .off
        intakeBox.state = board.autoIntake ? .on : .off
        thresholdPopup.selectItem(withTag: board.threshold)
        status.stringValue = message ?? board.statusLine
        status.textColor = message == nil ? Self.muted : Self.red
        usage.stringValue = board.usageLine
        let known = repositories()
        if repositoryField.objectValues as? [String] != known {
            repositoryField.removeAllItems()
            repositoryField.addItems(withObjectValues: known)
            if repositoryField.stringValue.isEmpty, let first = known.first { repositoryField.stringValue = first }
        }
        let empty = board.autoIntake
            ? "看板是空的。归到某个项目下的待办会自己进来；也可以在上面手写一个任务。"
            : "看板是空的。在上面写一个任务，选好仓库，加入看板。"
        let next = Rendered(tasks: board.tasks, returned: board.returned, empty: empty)
        guard rendered != next else { return }
        rendered = next
        for view in rows.arrangedSubviews { rows.removeArrangedSubview(view); view.removeFromSuperview() }
        let open = board.openTasks, closed = board.tasks.filter { !$0.isOpen }
        if open.isEmpty {
            rows.addArrangedSubview(label(empty, size: 12, color: Self.muted, identifier: "autopilot-empty"))
        }
        for task in open { add(task) }
        if !closed.isEmpty {
            rows.addArrangedSubview(label("已验收 \(closed.count) 个", size: 11, color: Self.muted, identifier: "autopilot-closed"))
            for task in closed.suffix(5) { add(task) }
        }
        if !board.returned.isEmpty {
            rows.addArrangedSubview(label("已退回 \(board.returned.count) 条待办：不适合在副本里做，仍在你的待办里", size: 11,
                                          color: Self.muted, identifier: "autopilot-returned"))
            for todo in board.returned { add(todo) }
        }
    }

    private func add(_ todo: AutopilotBoard.ReturnedTodo) {
        let title = label(todo.title, size: 12, weight: .medium, color: Self.ink, identifier: "autopilot-returned-title:\(todo.note)")
        let reason = label(todo.reason, size: 11, color: Self.muted, identifier: "autopilot-returned-reason:\(todo.note)")
        reason.toolTip = todo.reason
        reason.setContentHuggingPriority(.init(1), for: .horizontal)
        let row = line([title, reason])
        if let report = todo.report {
            row.addArrangedSubview(AutopilotButton("汇报", identifier: "autopilot-returned-report:\(todo.note)") { [weak self] in
                self?.onOpen?(URL(fileURLWithPath: report))
            })
        }
    }

    private func label(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular, color: NSColor, identifier: String) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = .systemFont(ofSize: size, weight: weight)
        field.textColor = color
        field.lineBreakMode = .byTruncatingTail
        field.identifier = NSUserInterfaceItemIdentifier(identifier)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    private func color(for status: String) -> NSColor {
        switch status {
        case "needs_confirmation", "failed", "blocked": return Self.red
        case "review", "accepted": return Self.green
        case "running", "working": return Self.blue
        default: return Self.muted
        }
    }

    private func line(_ views: [NSView]) -> NSStackView {
        let line = NSStackView(views: views)
        line.orientation = .horizontal
        line.alignment = .firstBaseline
        line.spacing = 8
        line.translatesAutoresizingMaskIntoConstraints = false
        rows.addArrangedSubview(line)
        line.widthAnchor.constraint(equalTo: rows.widthAnchor).isActive = true
        rows.setCustomSpacing(4, after: line)
        return line
    }

    private func add(_ task: AutopilotTask) {
        let title = label(task.title, size: 13, weight: .semibold, color: Self.ink, identifier: "autopilot-title:\(task.id)")
        title.toolTip = task.detail.isEmpty ? task.title : task.detail
        var facts = [task.statusLabel, task.repoName]
        if task.sourceNote != nil { facts.append("来自待办") }
        if task.rounds > 0 { facts.append("\(task.rounds) 轮") }
        if task.cost > 0 { facts.append(String(format: "约 $%.2f", task.cost)) }
        let state = label(facts.joined(separator: " · "), size: 11, weight: .medium, color: color(for: task.status),
                          identifier: "autopilot-status:\(task.id)")
        state.setContentHuggingPriority(.init(1), for: .horizontal)
        let head = line([title, state])
        if let report = task.report {
            head.addArrangedSubview(AutopilotButton("汇报", identifier: "autopilot-report:\(task.id)") { [weak self] in
                self?.onOpen?(URL(fileURLWithPath: report))
            })
        }
        if let worktree = task.worktree {
            let copy = AutopilotButton("副本", identifier: "autopilot-worktree:\(task.id)") { [weak self] in
                self?.onOpen?(URL(fileURLWithPath: worktree, isDirectory: true))
            }
            copy.toolTip = "\(worktree)\n分支 \(task.branch ?? "")（只在本地）"
            head.addArrangedSubview(copy)
        }
        if task.isOpen {
            let say = AutopilotButton("补充说明", identifier: "autopilot-note:\(task.id)") { [weak self] in self?.promptNote(task) }
            say.toolTip = "给它一句新的要求或反馈；已停下的任务会接着做"
            head.addArrangedSubview(say)
        }
        if task.canPause {
            head.addArrangedSubview(AutopilotButton("暂停", identifier: "autopilot-pause:\(task.id)") { [weak self] in self?.onAction?("pause", task) })
        }
        if task.canResume {
            head.addArrangedSubview(AutopilotButton(task.status == "review" ? "再做一轮" : "继续", identifier: "autopilot-resume:\(task.id)") { [weak self] in
                self?.onAction?("resume", task)
            })
        }
        if task.status == "review" {
            let accept = AutopilotButton("验收", identifier: "autopilot-accept:\(task.id)") { [weak self] in self?.onAction?("accept", task) }
            accept.toolTip = "标记为已验收。分支和副本留在原处，由你决定是否合并"
            head.addArrangedSubview(accept)
        }
        if task.status != "running" {
            let remove = AutopilotButton("移除", identifier: "autopilot-remove:\(task.id)") { [weak self] in self?.onAction?("remove", task) }
            remove.toolTip = task.sourceNote == nil ? "从看板移除。副本和分支不会被删除"
                : "从看板移除。这条待办不会再被自动接手，仍在你的待办里。副本和分支不会被删除"
            head.addArrangedSubview(remove)
        }
        let summary = [task.lastResult, task.summary].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " — ")
        if !summary.isEmpty {
            let detail = label(summary, size: 11, color: Self.muted, identifier: "autopilot-summary:\(task.id)")
            detail.toolTip = summary
            rows.addArrangedSubview(detail)
            rows.setCustomSpacing(4, after: detail)
        }
        for confirmation in task.pending {
            let question = confirmation.isQuestion
            let what = label("\(question ? "需要你答复" : "需要确认")：\(confirmation.summary)", size: 11, weight: .medium, color: Self.red,
                             identifier: "autopilot-confirm:\(confirmation.id)")
            what.toolTip = question ? "\(confirmation.summary)\n完整的问题在汇报里。" : "\(confirmation.summary)\n\(confirmation.reason)"
            what.setContentHuggingPriority(.init(1), for: .horizontal)
            let approve = AutopilotButton(question ? "同意" : "批准", identifier: "autopilot-approve:\(confirmation.id)") { [weak self] in
                self?.onDecide?(confirmation, task, true)
            }
            approve.toolTip = question ? "按它建议的做。想具体回答，用「补充说明」：发送后它会带着你的话接着做"
                : "只放行这一条完全相同的命令"
            let deny = AutopilotButton(question ? "不同意" : "拒绝", identifier: "autopilot-deny:\(confirmation.id)") { [weak self] in
                self?.onDecide?(confirmation, task, false)
            }
            _ = line([what, approve, deny])
        }
        if let last = rows.arrangedSubviews.last { rows.setCustomSpacing(14, after: last) }
    }

    private func promptNote(_ task: AutopilotTask) {
        let deliver: (String) -> Void = { [weak self] text in self?.onNote?(text, task) }
        if let askNote { askNote(task, deliver); return }
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = "补充说明：\(task.title)"
        alert.informativeText = "下一轮开始时会告诉它。"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 360, height: 60))
        field.placeholderString = "比如：测试也补上；不要改公共接口"
        alert.accessoryView = field
        alert.addButton(withTitle: "发送")
        alert.addButton(withTitle: "取消")
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn { deliver(field.stringValue) }
        }
    }

    @objc private func toggled() { onToggle?(enableBox.state == .on) }
    @objc private func intakeToggled() { onAutoIntake?(intakeBox.state == .on) }
    @objc private func thresholdChosen() { onThreshold?(thresholdPopup.selectedTag()) }
    @objc private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "选择仓库"
        if panel.runModal() == .OK, let url = panel.url { repositoryField.stringValue = url.path }
    }
    @objc private func addTask() {
        let title = titleField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { NSSound.beep(); return }
        onAdd?(title, repositoryField.stringValue, detailField.stringValue)
        titleField.stringValue = ""
        detailField.stringValue = ""
    }

    private func buildInterface(in window: NSWindow) {
        let root = NSView()
        window.contentView = root
        enableBox = NSButton(checkboxWithTitle: "开启自主工作", target: self, action: #selector(toggled))
        enableBox.identifier = NSUserInterfaceItemIdentifier("autopilot-enabled")
        enableBox.font = .systemFont(ofSize: 14, weight: .semibold)
        intakeBox = NSButton(checkboxWithTitle: "自动接手待办", target: self, action: #selector(intakeToggled))
        intakeBox.identifier = NSUserInterfaceItemIdentifier("autopilot-intake")
        intakeBox.font = .systemFont(ofSize: 12)
        intakeBox.toolTip = "开着时，归到某个项目下的待办会自己进看板，一次最多拿两条。项目目录里有好几个仓库时，先只读地判断该在哪个仓库做；不适合靠改代码推进的会原样退回。"
        let before = label("剩余用量高于", size: 12, color: Self.ink, identifier: "autopilot-threshold-before")
        thresholdPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        thresholdPopup.identifier = NSUserInterfaceItemIdentifier("autopilot-threshold")
        thresholdPopup.controlSize = .small
        for percent in AutopilotBoard.thresholds {
            thresholdPopup.addItem(withTitle: "\(percent)%")
            thresholdPopup.lastItem?.tag = percent
        }
        thresholdPopup.target = self
        thresholdPopup.action = #selector(thresholdChosen)
        let after = label("才开工", size: 12, color: Self.ink, identifier: "autopilot-threshold-after")
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let top = NSStackView(views: [enableBox, intakeBox, spacer, before, thresholdPopup, after])
        top.setCustomSpacing(14, after: enableBox)
        top.orientation = .horizontal
        top.alignment = .centerY
        top.spacing = 6
        for field in [status, usage] {
            field.font = .systemFont(ofSize: 11)
            field.textColor = Self.muted
            field.lineBreakMode = .byTruncatingTail
        }
        status.identifier = NSUserInterfaceItemIdentifier("autopilot-state")
        usage.identifier = NSUserInterfaceItemIdentifier("autopilot-usage")

        titleField.placeholderString = "新任务：想让它做什么"
        titleField.identifier = NSUserInterfaceItemIdentifier("autopilot-new-title")
        repositoryField.placeholderString = "仓库文件夹"
        repositoryField.identifier = NSUserInterfaceItemIdentifier("autopilot-new-repository")
        repositoryField.completes = true
        detailField.placeholderString = "补充说明（可选）：范围、验收标准、不要动的地方"
        detailField.identifier = NSUserInterfaceItemIdentifier("autopilot-new-detail")
        for field in [titleField, detailField, repositoryField] as [NSTextField] {
            field.font = .systemFont(ofSize: 12)
            field.controlSize = .small
        }
        let choose = AutopilotButton("选择…", identifier: "autopilot-choose") { [weak self] in self?.chooseFolder() }
        let addButton = AutopilotButton("加入看板", identifier: "autopilot-add") { [weak self] in self?.addTask() }
        addButton.keyEquivalent = "\r"
        let repositoryLine = NSStackView(views: [repositoryField, choose, addButton])
        repositoryLine.orientation = .horizontal
        repositoryLine.spacing = 6
        let form = NSStackView(views: [titleField, detailField, repositoryLine])
        form.orientation = .vertical
        form.alignment = .leading
        form.spacing = 6
        for view in [titleField, detailField, repositoryLine] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            view.widthAnchor.constraint(equalTo: form.widthAnchor).isActive = true
        }

        rows.orientation = .vertical
        rows.alignment = .leading
        rows.spacing = 6
        rows.translatesAutoresizingMaskIntoConstraints = false
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.documentView = rows
        let footnote = NSTextField(wrappingLabelWithString:
            "每个任务都在自己的 git worktree 副本和本地分支里做，你的工作目录不会被改动。推送、开/合 PR、部署、发布、连远端机器、写远端接口或数据库、发消息等操作会被拦下并排到这里等你确认，批准后只放行那一条命令。剩余用量低于设定比例时自动停下，恢复后接着做。自动接手的待办仍在你的待办里，标着「已交给自主工作」；任务验收或移除后标记消失，待办本身由你划掉。")
        footnote.font = .systemFont(ofSize: 11)
        footnote.textColor = Self.muted
        for view in [top, status, usage, form, scroll, footnote] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
        }
        let edge: CGFloat = 20
        NSLayoutConstraint.activate([
            top.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
            top.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: edge),
            top.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -edge),
            status.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 6),
            status.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: edge),
            status.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -edge),
            usage.topAnchor.constraint(equalTo: status.bottomAnchor, constant: 2),
            usage.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: edge),
            usage.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -edge),
            form.topAnchor.constraint(equalTo: usage.bottomAnchor, constant: 12),
            form.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: edge),
            form.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -edge),
            scroll.topAnchor.constraint(equalTo: form.bottomAnchor, constant: 14),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: edge),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            scroll.bottomAnchor.constraint(equalTo: footnote.topAnchor, constant: -12),
            footnote.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: edge),
            footnote.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -edge),
            footnote.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14),
            rows.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            rows.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            rows.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor, constant: -10),
        ])
    }
}
