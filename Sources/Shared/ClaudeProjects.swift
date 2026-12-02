import Foundation
import Darwin

/// The custom groups of the Claude desktop sidebar, which are the person's
/// projects, and which conversation is filed under which. Read-only: the
/// Claude app owns this file and nothing here ever writes to it.
struct ClaudeSidebarGroups: Equatable {
    struct Group: Equatable { var id: String; var name: String }
    var groups: [Group] = []
    /// Session id (`local_…`) → group id (`cg-…`).
    var assignments: [String: String] = [:]

    static var defaultURL: URL {
        if let path = ProcessInfo.processInfo.environment["DEWDESK_CLAUDE_CONFIG"], path.hasPrefix("/") {
            return URL(fileURLWithPath: path)
        }
        let home = getpwuid(getuid()).flatMap { $0.pointee.pw_dir }.map { String(cString: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.path
        return URL(fileURLWithPath: home).appendingPathComponent("Library/Application Support/Claude/claude_desktop_config.json")
    }

    static func read(from url: URL = defaultURL) -> ClaudeSidebarGroups? {
        guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= 8 * 1024 * 1024,
              let data = try? Data(contentsOf: url) else { return nil }
        return parse(data)
    }

    /// `preferences.epitaxyPrefs["dframe-group-scopes"][<account>/<org>]`
    /// holds `groups` and `assignments` (keyed `code:<session id>`).
    static func parse(_ data: Data) -> ClaudeSidebarGroups? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let prefs = (root["preferences"] as? [String: Any])?["epitaxyPrefs"] as? [String: Any] else { return nil }
        guard let scopes = prefs["dframe-group-scopes"] as? [String: Any] else { return ClaudeSidebarGroups() }
        var result = ClaudeSidebarGroups()
        var seen = Set<String>()
        for scope in scopes.keys.sorted() {
            guard let value = scopes[scope] as? [String: Any] else { continue }
            for group in value["groups"] as? [[String: Any]] ?? [] {
                guard let id = group["id"] as? String, PendingNote.isProjectID(id),
                      (group["mode"] as? String ?? "code") == "code",
                      let name = ClaudeTranscriptAccumulator.publicText(group["name"], limit: 80),
                      seen.insert(id).inserted, result.groups.count < 200 else { continue }
                result.groups.append(Group(id: id, name: name))
            }
            for (key, group) in value["assignments"] as? [String: Any] ?? [:] {
                guard key.hasPrefix("code:"), let group = group as? String, PendingNote.isProjectID(group) else { continue }
                let session = String(key.dropFirst("code:".count))
                if ReplyItem.isSessionID(session) { result.assignments[session] = group }
            }
        }
        result.assignments = result.assignments.filter { seen.contains($0.value) }
        return result
    }
}

/// Dewdesk's own additions to the Claude groups: which conversation leads
/// each project, conversations filed here but not (yet) in the sidebar, and
/// tasks the person just started in Claude, until their conversation appears.
struct ProjectBoardOverlay: Codable, Equatable {
    struct Start: Codable, Equatable {
        var note: String?
        var project: String
        var folder: String?
        var at: Date
        /// True when this start creates the project's coordinating conversation.
        var coordinator: Bool? = nil
    }
    var coordinators: [String: String] = [:]
    var sessionProjects: [String: String] = [:]
    var starts: [Start] = []
    /// Tasks Dewdesk already filed by itself once; it never refiles them, so
    /// taking one out of a project by hand sticks.
    var autoFiled: [String]? = nil

    static let startWindow: TimeInterval = 15 * 60
    static let maximumEntries = 2000

    static func load(from url: URL) -> ProjectBoardOverlay {
        guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= 1024 * 1024,
              let data = try? Data(contentsOf: url),
              var overlay = try? JSONDecoder().decode(ProjectBoardOverlay.self, from: data) else { return ProjectBoardOverlay() }
        overlay.coordinators = overlay.coordinators.filter { PendingNote.isProjectID($0.key) && ReplyItem.isSessionID($0.value) }
        overlay.sessionProjects = overlay.sessionProjects.filter { ReplyItem.isSessionID($0.key) && PendingNote.isProjectID($0.value) }
        overlay.starts = overlay.starts.filter { PendingNote.isProjectID($0.project) }
        overlay.autoFiled = overlay.autoFiled.map { Array($0.suffix(Self.maximumEntries)) }
        return overlay
    }

    func save(to url: URL) throws {
        var bounded = self
        if bounded.sessionProjects.count > Self.maximumEntries {
            bounded.sessionProjects = Dictionary(uniqueKeysWithValues: bounded.sessionProjects.sorted { $0.key < $1.key }.prefix(Self.maximumEntries).map { ($0.key, $0.value) })
        }
        bounded.starts = Array(bounded.starts.suffix(50))
        bounded.autoFiled = bounded.autoFiled.map { Array($0.suffix(Self.maximumEntries)) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(bounded).write(to: url, options: .atomic)
    }

    /// Ties conversations that appeared after a start to that start. Returns
    /// what was matched so the caller can retire the task it replaced.
    mutating func claimStarts(records: [ClaudeDesktopSessionRecord], filed: Set<String>,
                              now: Date) -> [(start: Start, session: String)] {
        starts.removeAll { now.timeIntervalSince($0.at) > Self.startWindow }
        var claimed: [(Start, String)] = [], taken = filed.union(sessionProjects.keys)
        let fresh = records.filter { !$0.archived && !$0.scheduled && $0.parent == nil && !taken.contains($0.id) }
            .sorted { ($0.created ?? .distantPast) < ($1.created ?? .distantPast) }
        var remaining: [Start] = []
        for start in starts.sorted(by: { $0.at < $1.at }) {
            guard let match = fresh.first(where: { record in
                guard !taken.contains(record.id), let created = record.created else { return false }
                return created >= start.at.addingTimeInterval(-5) && created <= start.at.addingTimeInterval(Self.startWindow)
                    && (start.folder == nil || record.folder == start.folder)
            }) else { remaining.append(start); continue }
            taken.insert(match.id)
            sessionProjects[match.id] = start.project
            if start.coordinator == true { coordinators[start.project] = match.id }
            claimed.append((start, match.id))
        }
        starts = remaining
        return claimed
    }
}

/// A task on the 自主工作 board, as far as projects need to know it.
struct ProjectAutopilotTask: Equatable {
    var id: String
    var title: String
    /// queued / working / running / needs_confirmation / review / blocked / failed / paused / accepted
    var status: String
    var statusLabel: String
    var project: String?
    var parentSession: String?
    var summary: String?
    var report: String?
    /// The first command still waiting for the person's yes or no.
    var pendingConfirmation: (id: String, summary: String)? = nil

    static func == (a: ProjectAutopilotTask, b: ProjectAutopilotTask) -> Bool {
        a.id == b.id && a.title == b.title && a.status == b.status && a.statusLabel == b.statusLabel && a.project == b.project
            && a.parentSession == b.parentSession && a.summary == b.summary && a.report == b.report
            && a.pendingConfirmation?.id == b.pendingConfirmation?.id && a.pendingConfirmation?.summary == b.pendingConfirmation?.summary
    }

    var canPause: Bool { ["queued", "working", "running"].contains(status) }
    var canResume: Bool { ["paused", "blocked", "failed", "review"].contains(status) }

    var needsYou: Bool { ["needs_confirmation", "review", "blocked", "failed"].contains(status) }
    var isRunning: Bool { ["working", "running"].contains(status) }
}

/// One line of a project: a conversation, or a task not yet started.
struct ProjectEntry: Equatable {
    enum Status: Equatable {
        case running
        case waiting(ReplyItem.Kind)
        case idle
        case todo
        /// Worked on by 自主工作; the label is the board's own status word.
        case autopilot(needsYou: Bool, running: Bool, label: String)
    }
    var id: String
    var title: String
    var detail: String? = nil
    var status: Status
    var since: Date
    /// Where it opens: the conversation in Claude, or the task's own link.
    var link: URL? = nil
    /// 0 for a direct subtask, 1+ for conversations forked from one.
    var depth = 0
    /// A task not started yet.
    var isNote: Bool { status == .todo }
    /// The person's own task behind this line, started or not. Only they remove it.
    var noteID: String? = nil
    /// Handed to 自主工作; its progress lives on the 自主工作 board.
    var handedToAutopilot = false
    var folder: String? = nil
    var priority: Int = PendingNote.normalPriority
    /// For entries not filed anywhere: the project they most likely belong to.
    var suggestion: String? = nil
    /// Filed in Dewdesk but not (yet) in the Claude sidebar's group.
    var onlyInDewdesk = false
    /// For a 自主工作 task: what the person can do with it.
    struct Pilot: Equatable {
        var task: String
        var status: String
        var canPause: Bool
        var canResume: Bool
        var confirmation: String?
        var confirmationText: String?
    }
    var pilot: Pilot? = nil

    var needsYou: Bool {
        if case .waiting(let kind) = status { return kind != .finished }
        if case .autopilot(let needsYou, _, _) = status { return needsYou }
        return false
    }
    var isRunning: Bool {
        if status == .running { return true }
        if case .autopilot(_, let running, _) = status { return running }
        return false
    }
    var isAutopilot: Bool { if case .autopilot = status { return true }; return false }

    var statusLabel: String {
        switch status {
        case .running: return "在跑"
        case .waiting(let kind): return kind == .finished ? "做完待看" : kind == .approval ? "等你确认" : "等你回复"
        case .idle: return "空闲"
        case .todo: return "待开始"
        case .autopilot(_, _, let label): return "自主工作 · \(label)"
        }
    }

    fileprivate var rank: Int {
        switch status {
        case .waiting(let kind): return kind == .finished ? 3 : 0
        case .running: return 1
        case .todo: return 2
        case .idle: return 4
        case .autopilot(let needsYou, let running, _): return needsYou ? 0 : running ? 1 : 2
        }
    }
}

struct Project: Equatable {
    static let unfiledID = ""
    var id: String
    var name: String
    var coordinator: ProjectEntry?
    var entries: [ProjectEntry]

    var isUnfiled: Bool { id == Self.unfiledID }
    /// Conversations filed here in Dewdesk that the Claude sidebar does not show in this group yet.
    var unsynced: [ProjectEntry] { entries.filter(\.onlyInDewdesk) + (coordinator.map { $0.onlyInDewdesk ? [$0] : [] } ?? []) }
    private var all: [ProjectEntry] { (coordinator.map { [$0] } ?? []) + entries }
    var needsYou: Int { all.filter(\.needsYou).count }
    var running: Int { all.filter(\.isRunning).count }
    var todo: Int { entries.filter(\.isNote).count }
    var unread: Int { all.filter { $0.status == .waiting(.finished) }.count }
    var hasActivity: Bool { needsYou + running + todo + unread > 0 }

    var summary: String {
        var parts: [String] = []
        if needsYou > 0 { parts.append("\(needsYou) 个等你") }
        if running > 0 { parts.append("\(running) 个在跑") }
        if todo > 0 { parts.append("\(todo) 个待开始") }
        if unread > 0 { parts.append("\(unread) 个做完待看") }
        return parts.isEmpty ? "没有进行中的事" : parts.joined(separator: " · ")
    }

    /// The folder new conversations for this project should start in.
    var folder: String? {
        if let folder = coordinator?.folder { return folder }
        var counts: [String: Int] = [:]
        for entry in entries { if let folder = entry.folder { counts[folder, default: 0] += 1 } }
        return counts.max { $0.value != $1.value ? $0.value < $1.value : $0.key > $1.key }?.key
    }
}

enum ProjectBoard {
    /// Conversations nobody filed are shown only while they are recent.
    static let unfiledWindow: TimeInterval = 14 * 86_400

    static func build(groups: ClaudeSidebarGroups, overlay: ProjectBoardOverlay, records: [ClaudeDesktopSessionRecord],
                      live: [String: ClaudeDesktopLiveState], replies: [ReplyItem], notes: [PendingNote],
                      autopilot: [ProjectAutopilotTask] = [], now: Date = Date()) -> [Project] {
        let known = Set(groups.groups.map(\.id))
        let byID = Dictionary(records.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let replyByID = Dictionary(replies.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        // A conversation started from a task is shown as that task.
        let started = Dictionary(notes.compactMap { note in note.session.flatMap { ReplyItem.isSessionID($0) ? ($0, note) : nil } },
                                 uniquingKeysWith: { first, _ in first })
        let visible = records.filter { !$0.archived && !$0.scheduled && started[$0.id] == nil }
        func direct(_ id: String) -> String? {
            [groups.assignments[id], overlay.sessionProjects[id]].compactMap { $0 }.first { known.contains($0) }
        }
        /// A fork belongs where its ancestors are, unless filed itself.
        func project(of record: ClaudeDesktopSessionRecord) -> String? {
            var current: ClaudeDesktopSessionRecord? = record, hops = 0
            while let node = current, hops < 32 {
                if let found = direct(node.id) { return found }
                current = node.parent.flatMap { byID[$0] }
                hops += 1
            }
            return nil
        }
        func entry(_ record: ClaudeDesktopSessionRecord) -> ProjectEntry {
            let mine = overlay.sessionProjects[record.id].flatMap { known.contains($0) ? $0 : nil }
            let synced = groups.assignments[record.id] != nil
            let status: ProjectEntry.Status
            if live[record.id]?.run == .busy { status = .running }
            else if let reply = replyByID[record.id] { status = .waiting(reply.kind) }
            else { status = .idle }
            let since = replyByID[record.id]?.since ?? record.active ?? record.edge ?? now
            var item = ProjectEntry(id: record.id, title: record.title, detail: replyByID[record.id]?.ask, status: status,
                                    since: since, link: ReplyItem(id: record.id, title: "x", kind: .finished, since: now, turn: "x").link,
                                    folder: record.folder)
            // Forks follow their parent in the sidebar on their own; only a
            // conversation filed by itself needs moving there.
            item.onlyInDewdesk = mine != nil && !synced && record.parent.flatMap({ byID[$0] }).flatMap(project(of:)) != mine
            return item
        }
        var members: [String: [ClaudeDesktopSessionRecord]] = [:]
        for record in visible {
            let target = project(of: record) ?? Project.unfiledID
            if target == Project.unfiledID, now.timeIntervalSince(record.active ?? .distantPast) > unfiledWindow { continue }
            members[target, default: []].append(record)
        }
        var projects: [Project] = []
        for (id, name) in groups.groups.map({ ($0.id, $0.name) }) + [(Project.unfiledID, "未归类")] {
            let sessions = members[id] ?? []
            let inside = Set(sessions.map(\.id))
            let coordinatorID = overlay.coordinators[id].flatMap { inside.contains($0) ? $0 : nil }
                ?? sessions.filter { $0.title.contains("统筹") && $0.parent.map { !inside.contains($0) } ?? true }
                    .max { ($0.active ?? .distantPast) < ($1.active ?? .distantPast) }?.id
            var children: [String: [ClaudeDesktopSessionRecord]] = [:], roots: [ClaudeDesktopSessionRecord] = []
            for record in sessions where record.id != coordinatorID {
                if let parent = record.parent, inside.contains(parent), parent != coordinatorID { children[parent, default: []].append(record) }
                else { roots.append(record) }
            }
            func order(_ a: ProjectEntry, _ b: ProjectEntry) -> Bool {
                if a.rank != b.rank { return a.rank < b.rank }
                if a.priority != b.priority { return a.priority > b.priority }
                return a.since > b.since
            }
            var flat: [ProjectEntry] = []
            func add(_ record: ClaudeDesktopSessionRecord, depth: Int) {
                guard depth < 8 else { return }
                var item = entry(record); item.depth = depth
                flat.append(item)
                for child in (children[record.id] ?? []).sorted(by: { order(entry($0), entry($1)) }) { add(child, depth: depth + 1) }
            }
            let taskNotes = notes.filter { note in
                let filed = note.project.flatMap { known.contains($0) ? $0 : nil } ?? Project.unfiledID
                return filed == id
            }.map { note -> ProjectEntry in
                let lines = note.text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
                let link = lines.compactMap { line -> URL? in
                    guard line.hasPrefix("https://") || line.hasPrefix("http://"), line.utf8.count <= 2048 else { return nil }
                    return URL(string: line.trimmingCharacters(in: .whitespaces))
                }.first
                let rest = lines.dropFirst().filter { !$0.hasPrefix("http") }.joined(separator: " ")
                let title = String((lines.first ?? note.text).prefix(160))
                // Started in Claude: the line follows that conversation, under the task's own words.
                if let session = note.session, let record = byID[session], !record.archived {
                    var item = entry(record)
                    item.title = title
                    item.detail = item.detail ?? (rest.isEmpty ? nil : String(rest.prefix(240)))
                    item.noteID = note.id
                    item.priority = note.priorityLevel
                    item.onlyInDewdesk = false
                    return item
                }
                var item = ProjectEntry(id: note.id, title: title,
                                        detail: rest.isEmpty ? nil : String(rest.prefix(240)), status: .todo, since: note.createdAt,
                                        link: link, priority: note.priorityLevel)
                item.noteID = note.id
                if note.session == "autopilot" {
                    item.handedToAutopilot = true
                    item.detail = "已交给自主工作" + (item.detail.map { " · \($0)" } ?? "")
                }
                return item
            }
            // 自主工作 tasks: filed by their own project label, or under the
            // project of the conversation they were forked from.
            let pilot = autopilot.filter { task in
                guard task.status != "accepted" else { return false }
                let filed = task.project.flatMap { known.contains($0) ? $0 : nil }
                    ?? task.parentSession.flatMap { byID[$0] }.flatMap(project(of:)) ?? Project.unfiledID
                return filed == id
            }.map { task -> ProjectEntry in
                var item = ProjectEntry(id: "autopilot-\(task.id)", title: task.title,
                                        detail: task.pendingConfirmation.map { "要运行：\($0.summary)" } ?? task.summary,
                                        status: .autopilot(needsYou: task.needsYou, running: task.isRunning, label: task.statusLabel),
                                        since: now, link: task.report.flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : nil })
                item.pilot = .init(task: task.id, status: task.status, canPause: task.canPause, canResume: task.canResume,
                                   confirmation: task.pendingConfirmation?.id, confirmationText: task.pendingConfirmation?.summary)
                return item
            }
            let rootEntries = roots.map { ($0, entry($0)) } + (taskNotes + pilot).map { (nil as ClaudeDesktopSessionRecord?, $0) }
            for (record, item) in rootEntries.sorted(by: { order($0.1, $1.1) }) {
                if let record { add(record, depth: 0) } else { flat.append(item) }
            }
            let coordinator = coordinatorID.flatMap { byID[$0] }.map(entry)
            guard id != Project.unfiledID || !flat.isEmpty else { continue }
            projects.append(Project(id: id, name: name, coordinator: coordinator, entries: flat))
        }
        // Suggest where unfiled things belong, from the words they share with each project.
        if let index = projects.firstIndex(where: \.isUnfiled) {
            let vocabularies = projects.filter { !$0.isUnfiled }.map { project in
                (project.id, words(([project.name, project.coordinator?.title ?? ""] + project.entries.map(\.title)).joined(separator: " ")),
                 words(project.name))
            }
            for entryIndex in projects[index].entries.indices {
                let own = words(projects[index].entries[entryIndex].title + " " + (projects[index].entries[entryIndex].detail ?? ""))
                let scored = vocabularies.map { id, vocabulary, name in
                    (id, own.intersection(vocabulary).count + 2 * own.intersection(name).count)
                }.sorted { $0.1 > $1.1 }
                if let best = scored.first, best.1 >= 2, best.1 > (scored.dropFirst().first?.1 ?? 0) {
                    projects[index].entries[entryIndex].suggestion = best.0
                }
            }
        }
        return projects
    }

    /// Tasks without a project that one project clearly fits, and that were
    /// never filed automatically before: (task id, project id).
    static func autoFiling(_ projects: [Project], overlay: ProjectBoardOverlay) -> [(String, String)] {
        let done = Set(overlay.autoFiled ?? [])
        return projects.first(where: \.isUnfiled)?.entries.compactMap { entry in
            guard entry.isNote, !done.contains(entry.id), let project = entry.suggestion else { return nil }
            return (entry.id, project)
        } ?? []
    }

    /// Drops Dewdesk filings the Claude sidebar now agrees with (or overrides):
    /// from then on the sidebar is the record.
    static func pruneSynced(_ overlay: inout ProjectBoardOverlay, groups: ClaudeSidebarGroups) -> Bool {
        let before = overlay.sessionProjects.count
        overlay.sessionProjects = overlay.sessionProjects.filter { groups.assignments[$0.key] == nil }
        return overlay.sessionProjects.count != before
    }

    /// A Claude conversation draft that moves these conversations into the
    /// project's sidebar group with Claude's own sidebar tool. The person
    /// presses send; the draft then files itself away.
    static func sidebarSyncLink(for project: Project, sessions: [ProjectEntry]) -> URL? {
        guard !project.isUnfiled, !sessions.isEmpty else { return nil }
        let list = sessions.prefix(40).map { "- \($0.id)（\($0.title)）" }.joined(separator: "\n")
        let prompt = """
            【Dewdesk 同步侧边栏】请用 mcp__ccd_sidebar__move_sessions 把下面的会话移到 Claude 侧边栏分组「\(project.name)」（group_id: \(project.id)）：
            \(list)

            如果某个会话是嵌套的子会话、工具要求连同父会话一起移动，就跳过它并在结果里说明，不要移动父会话。
            做完后用 mcp__ccd_session_mgmt__archive_session（session_id: "self"）归档当前这个会话，它只是一次性的同步；归档如果需要确认或没成功，就不用管。只回一句结果。
            """
        return newConversationLink(prompt: prompt, folder: nil)
    }

    /// Lower-cased ASCII words and Chinese character pairs, minus filler.
    static func words(_ text: String) -> Set<String> {
        var result = Set<String>(), ascii = "", han: [Character] = []
        let stop: Set<String> = ["the", "and", "for", "btw", "fork", "of", "to", "in", "on", "fix", "问题", "一下", "这个", "什么", "任务", "会话"]
        func flushASCII() { if ascii.count >= 2, !stop.contains(ascii) { result.insert(ascii) }; ascii = "" }
        func flushHan() {
            if han.count >= 2 { for i in 0..<(han.count - 1) { let pair = String(han[i...i + 1]); if !stop.contains(pair) { result.insert(pair) } } }
            han.removeAll()
        }
        for character in text.lowercased() {
            if character.isASCII, character.isLetter || character.isNumber { flushHan(); ascii.append(character) }
            else if let scalar = character.unicodeScalars.first, (0x4E00...0x9FFF).contains(scalar.value) { flushASCII(); han.append(character) }
            else { flushASCII(); flushHan() }
        }
        flushASCII(); flushHan()
        return result
    }

    /// One visitor per project with something for the person: the room shows
    /// directions, not individual tasks. Seats follow the sidebar order.
    static func visitors(_ projects: [Project]) -> [PendingNote] {
        projects.enumerated().compactMap { index, project in
            guard project.needsYou + project.todo + project.unread > 0 else { return nil }
            let oldest = ([project.coordinator].compactMap { $0 } + project.entries)
                .filter { $0.needsYou || $0.isNote || $0.status == .waiting(.finished) }.map(\.since).min() ?? Date()
            var note = PendingNote(id: "project-\(project.isUnfiled ? "unfiled" : project.id)",
                                   text: "\(project.name)\n\(project.summary)", createdAt: oldest,
                                   slot: project.isUnfiled ? 999 : index)
            let top = project.entries.filter(\.isNote).map(\.priority).max() ?? PendingNote.normalPriority
            if project.needsYou > 0 || top == PendingNote.highPriority { note.priority = PendingNote.highPriority }
            return note
        }
    }

    /// Opens a new Claude conversation with the task already typed in, in the
    /// project's folder. The person still presses send.
    static func startLink(task: String, project: Project) -> URL? {
        var prompt = "【\(project.name)】\(task)"
        if let coordinator = project.coordinator { prompt += "\n\n（这是「\(project.name)」方向的子任务，统筹会话是「\(coordinator.title)」。）" }
        return newConversationLink(prompt: prompt, folder: project.folder)
    }

    static func coordinatorLink(for project: Project) -> URL? {
        let open = project.entries.filter { !$0.isNote && $0.depth == 0 }.prefix(12).map { "- \($0.title)（\($0.statusLabel)）" }
        let todo = project.entries.filter(\.isNote).prefix(12).map { "- \($0.title)" }
        var prompt = "你是「\(project.name)」这个方向的统筹会话。请帮我梳理这个方向的目标、现状和下一步，后续的子任务会从这里 fork 出去。"
        if !open.isEmpty { prompt += "\n\n已有的会话：\n" + open.joined(separator: "\n") }
        if !todo.isEmpty { prompt += "\n\n还没开始的事：\n" + todo.joined(separator: "\n") }
        return newConversationLink(prompt: prompt, folder: project.folder)
    }

    static func newConversationLink(prompt: String, folder: String?) -> URL? {
        var components = URLComponents()
        components.scheme = "claude"; components.host = "code"; components.path = "/new"
        var items = [URLQueryItem(name: "q", value: String(prompt.prefix(1800)))]
        if let folder, folder.hasPrefix("/") { items.append(URLQueryItem(name: "folder", value: folder)) }
        components.queryItems = items
        return components.url
    }
}

/// Reads everything a project board needs off the main thread, every few seconds.
final class ProjectBoardObserver {
    struct Snapshot: Equatable {
        var groups: ClaudeSidebarGroups?
        var records: [ClaudeDesktopSessionRecord]
        var live: [String: ClaudeDesktopLiveState]
        var replies: [ReplyItem]
    }
    var onUpdate: ((Snapshot) -> Void)?
    private let queue = DispatchQueue(label: "virtual-workplace.projects-board", qos: .utility)
    private var timer: DispatchSourceTimer?
    private let configURL: URL
    private let sessionsRoot: URL?
    private let claudeHome: URL?

    init(configURL: URL = ClaudeSidebarGroups.defaultURL, sessionsRoot: URL? = nil, claudeHome: URL? = nil) {
        self.configURL = configURL; self.sessionsRoot = sessionsRoot; self.claudeHome = claudeHome
    }
    deinit { stop() }

    func start() {
        guard timer == nil else { return }
        let registry = ClaudeSessionScanner(home: claudeHome)
        let scanner = ClaudeReplyScanner(root: sessionsRoot) { registry.desktopStates() }
        let url = configURL
        var last: Snapshot?
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now(), repeating: 4.0, leeway: .milliseconds(500))
        source.setEventHandler { [weak self] in
            let replies = scanner.scan() ?? []
            let snapshot = Snapshot(groups: ClaudeSidebarGroups.read(from: url), records: scanner.records(),
                                    live: registry.desktopStates(), replies: replies)
            guard snapshot != last else { return }
            last = snapshot
            DispatchQueue.main.async { self?.onUpdate?(snapshot) }
        }
        timer = source
        source.resume()
    }

    func stop() { timer?.cancel(); timer = nil }
}
