import AppKit

@main
enum ProjectBoardTests {
    static var checks = 0
    static func expect(_ value: @autoclosure () -> Bool, _ message: String) {
        checks += 1
        if !value() { fatalError("FAIL: \(message)") }
    }

    static func main() throws {
        _ = NSApplication.shared
        let now = Date(timeIntervalSince1970: 1_796_000_000)
        let launch = "cg-launch", al = "cg-al", life = "cg-life"

        // Reading the Claude sidebar's groups.
        let config: [String: Any] = ["preferences": ["epitaxyPrefs": ["dframe-group-scopes": [
            "acct/org": ["groups": [["id": launch, "name": "新模型上线", "mode": "code"], ["id": al, "name": "Train  Pipeline\n稳定性", "mode": "code"],
                                    ["id": "cg-chat", "name": "聊天", "mode": "chat"], ["id": "bad id", "name": "x"], ["id": life, "name": "生活"]],
                         "assignments": ["code:local_coord": al, "code:local_task": al, "code:local_v3": launch,
                                         "code:local_gone": "cg-missing", "chat:local_x": launch, "code:evil": launch]]]]]]
        let groups = ClaudeSidebarGroups.parse(try JSONSerialization.data(withJSONObject: config))!
        expect(groups.groups.map(\.name) == ["新模型上线", "Train Pipeline 稳定性", "生活"], "code groups only, names flattened, bad ids dropped")
        expect(groups.assignments == ["local_coord": al, "local_task": al, "local_v3": launch], "only code sessions filed under a known group")
        let emptyPrefs = try JSONSerialization.data(withJSONObject: ["preferences": ["epitaxyPrefs": [:]]])
        expect(ClaudeSidebarGroups.parse(Data("{}".utf8)) == nil && ClaudeSidebarGroups.parse(emptyPrefs) == ClaudeSidebarGroups(),
               "no groups at all is empty, not an error")

        // Building projects.
        func record(_ id: String, _ title: String, parent: String? = nil, ago: TimeInterval = 600, folder: String = "/w",
                    archived: Bool = false, scheduled: Bool = false, created: TimeInterval? = nil) -> ClaudeDesktopSessionRecord {
            var r = ClaudeDesktopSessionRecord(id: "local_\(id)", title: title)
            r.parent = parent.map { "local_\($0)" }; r.active = now.addingTimeInterval(-ago); r.edge = r.active
            r.folder = folder; r.archived = archived; r.scheduled = scheduled
            r.created = created.map { now.addingTimeInterval(-$0) }
            return r
        }
        let records = [record("coord", "统筹"), record("task", "第二行问题修复", parent: "coord"), record("btw", "btw: 500 是什么",
                       parent: "task"), record("fork", "第三个问题", parent: "coord"), record("v3", "新模型上线", folder: "/w/v3"),
                       record("old", "很久以前的随手问题", ago: 30 * 86_400), record("fresh", "新模型重训脚本检查", ago: 100),
                       record("arch", "归档了", archived: true), record("cron", "每日日志", scheduled: true)]
        let live = ["local_fork": ClaudeDesktopLiveState(run: .busy, updatedAt: now)]
        let replies = [ReplyItem(id: "local_task", title: "x", kind: .blocked, ask: "要提交吗？", since: now.addingTimeInterval(-300), turn: "t")]
        var notes = [PendingNote(id: "n1", text: "下线旧模型\n顺便清理表", createdAt: now.addingTimeInterval(-900), slot: 0, project: launch),
                     PendingNote(id: "n2", text: "train pipeline 稳定性\nhttps://example.com/doc", createdAt: now.addingTimeInterval(-60), slot: 1),
                     PendingNote(id: "n3", text: "验证测试环境", createdAt: now, slot: 2, project: "cg-deleted")]
        notes[0].priority = PendingNote.highPriority
        var overlay = ProjectBoardOverlay()
        var projects = ProjectBoard.build(groups: groups, overlay: overlay, records: records, live: live, replies: replies,
                                          notes: notes, now: now)
        expect(projects.map(\.name) == ["新模型上线", "Train Pipeline 稳定性", "生活", "未归类"], "projects follow the sidebar, unfiled last")
        let alp = projects[1]
        expect(alp.coordinator?.id == "local_coord" && alp.coordinator?.title == "统筹", "a conversation called 统筹 leads its project")
        expect(alp.entries.map(\.id) == ["local_task", "local_btw", "local_fork"],
               "subtasks: waiting first (newest first), forks nested under what they came from: \(alp.entries.map(\.id))")
        expect(alp.entries[1].depth == 1 && alp.entries[0].depth == 0 && alp.entries[2].depth == 0,
               "a fork of a subtask is indented; a fork of the coordinator is a subtask")
        expect(alp.entries[0].statusLabel == "等你回复" && alp.entries[0].detail == "要提交吗？" && alp.entries[2].statusLabel == "在跑",
               "each line says where it stands")
        expect(alp.needsYou == 1 && alp.running == 1 && alp.summary == "1 个等你 · 1 个在跑", "the project counts what matters")
        let mp = projects[0]
        expect(mp.coordinator == nil && mp.entries.map(\.id) == ["n1", "local_v3"] && mp.entries[0].isNote
               && mp.entries[0].title == "下线旧模型" && mp.entries[0].detail == "顺便清理表" && mp.todo == 1,
               "a filed task waits in its project")
        expect(mp.folder == "/w/v3", "new conversations start where the project's conversations work")
        let unfiled = projects[3]
        expect(unfiled.entries.map(\.id) == ["n3", "n2", "local_fresh"],
               "recent unfiled conversations and tasks (including ones whose project was deleted) wait for a home; old ones do not")
        expect(unfiled.entries[1].suggestion == al && unfiled.entries[2].suggestion == launch && unfiled.entries[0].suggestion == nil
               && unfiled.entries[1].link?.absoluteString == "https://example.com/doc",
               "shared words suggest a project; none when unsure: \(unfiled.entries.map { $0.suggestion ?? "-" })")
        expect(!records.contains { $0.id == "local_arch" } || !projects.flatMap(\.entries).contains { $0.id == "local_arch" || $0.id == "local_cron" },
               "archived conversations and scheduled runs are not tasks")

        // Overlay: chosen coordinator, filing and starts.
        overlay.coordinators[al] = "local_task"
        overlay.sessionProjects["local_fresh"] = launch
        projects = ProjectBoard.build(groups: groups, overlay: overlay, records: records, live: live, replies: replies, notes: notes, now: now)
        expect(projects[1].coordinator?.id == "local_task" && projects[1].entries.map(\.id).contains("local_coord"),
               "the person can pick another coordinator")
        expect(projects[0].entries.contains { $0.id == "local_fresh" } && !(projects.last?.entries.contains { $0.id == "local_fresh" } ?? false),
               "a conversation filed in Dewdesk joins that project")
        // Filed only in Dewdesk: flagged, offered for syncing, and forgotten once the sidebar has it.
        let filedHere = projects[0].entries.first { $0.id == "local_fresh" }!
        expect(filedHere.onlyInDewdesk && projects[0].unsynced.map(\.id) == ["local_fresh"] && projects[1].unsynced.isEmpty,
               "a conversation filed in Dewdesk is marked until the Claude sidebar shows it there")
        let sync = ProjectBoard.sidebarSyncLink(for: projects[0], sessions: projects[0].unsynced)!
        let syncPrompt = URLComponents(url: sync, resolvingAgainstBaseURL: false)!.queryItems!.first { $0.name == "q" }!.value!
        expect(sync.path == "/new" && syncPrompt.contains("move_sessions") && syncPrompt.contains("local_fresh") && syncPrompt.contains(launch)
               && syncPrompt.contains("「新模型上线」") && syncPrompt.contains("archive_session"),
               "the sync draft names the conversations, the group and Claude's own sidebar tool")
        expect(ProjectBoard.sidebarSyncLink(for: projects[1], sessions: []) == nil, "nothing to sync, no draft")
        var synced = groups
        synced.assignments["local_fresh"] = launch
        var pruned = overlay
        expect(ProjectBoard.pruneSynced(&pruned, groups: synced) && pruned.sessionProjects["local_fresh"] == nil,
               "once Claude has it, the sidebar is the record")
        let afterSync = ProjectBoard.build(groups: synced, overlay: pruned, records: records, live: live, replies: replies, notes: notes, now: now)
        expect(afterSync[0].unsynced.isEmpty && afterSync[0].entries.contains { $0.id == "local_fresh" }, "and the mark goes away")

        overlay = ProjectBoardOverlay()
        overlay.starts = [.init(note: "n1", project: launch, folder: "/w", at: now.addingTimeInterval(-60)),
                          .init(note: nil, project: al, folder: "/elsewhere", at: now.addingTimeInterval(-30), coordinator: true),
                          .init(note: "n9", project: life, folder: nil, at: now.addingTimeInterval(-3600))]
        let started = [record("new1", "下线旧模型", ago: 5, created: 40), record("early", "更早的", ago: 5, created: 600),
                       record("new2", "统筹 AL", ago: 5, folder: "/elsewhere", created: 10)]
        let claimed = overlay.claimStarts(records: started, filed: [], now: now)
        expect(claimed.map(\.session) == ["local_new1", "local_new2"] && claimed[0].start.note == "n1", "each start claims the conversation it opened")
        expect(overlay.sessionProjects == ["local_new1": launch, "local_new2": al] && overlay.coordinators == [al: "local_new2"]
               && overlay.starts.isEmpty, "claimed conversations join their project; a coordinator start sets it; stale starts lapse")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("board-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try overlay.save(to: url)
        expect(ProjectBoardOverlay.load(from: url) == overlay, "the overlay survives a restart")
        try Data("{\"coordinators\": {\"evil\": \"x\"}, \"sessionProjects\": {}, \"starts\": []}".utf8).write(to: url)
        expect(ProjectBoardOverlay.load(from: url).coordinators.isEmpty, "malformed entries are dropped")

        // Automatic filing happens once per task.
        var filingOverlay = ProjectBoardOverlay()
        let unfiledNow = ProjectBoard.build(groups: groups, overlay: filingOverlay, records: records, live: live, replies: replies, notes: notes, now: now)
        expect(ProjectBoard.autoFiling(unfiledNow, overlay: filingOverlay).map { "\($0.0)>\($0.1)" } == ["n2>\(al)"],
               "only tasks (not conversations) with a clear fit are filed automatically")
        let chores = [PendingNote(id: "c1", text: "回复上周周报为何只有归因没 todo\n飞书 · 某人 @ 私聊", createdAt: now),
                      PendingNote(id: "c2", text: "总结结论：上线可行性", createdAt: now)]
        let choreBoard = ProjectBoard.build(groups: groups, overlay: ProjectBoardOverlay(), records: records, live: live, replies: replies,
                                            notes: notes + chores, now: now)
        expect(ProjectBoard.autoFiling(choreBoard, overlay: filingOverlay).map(\.0) == ["n2"],
               "a chore sharing only everyday words, or one word of a project name, stays unfiled")
        filingOverlay.autoFiled = ["n2"]
        expect(ProjectBoard.autoFiling(unfiledNow, overlay: filingOverlay).isEmpty, "and never twice, so a manual undo sticks")

        // Visitors and links.
        let visitors = ProjectBoard.visitors(ProjectBoard.build(groups: groups, overlay: ProjectBoardOverlay(), records: records, live: live,
                                                                 replies: replies, notes: notes, now: now), now: now)
        expect(visitors.map(\.id) == ["n1", "local_task", "n3", "n2"] && visitors.map(\.slot) == [0, 1, 2, 3]
               && visitors[1].text == "第二行问题修复\n等你回复 · Train Pipeline 稳定性\n要提交吗？"
               && visitors[1].priority == PendingNote.highPriority && visitors[2].text == "验证测试环境\n待开始",
               "one visitor per task or waiting conversation, never one per project")
        // The door follows 消息: no Lark todos, no stale questions, no own task that is running right now.
        var running = PendingNote(id: "n4", text: "第三个问题", createdAt: now, slot: 3); running.session = "local_fork"
        let extras = [PendingNote(id: "lark-om_1", text: "看下 MR\n飞书 · A @ B", createdAt: now, slot: 4), running]
        let staleReplies = replies + [ReplyItem(id: "local_old", title: "x", kind: .blocked, ask: "还要吗？",
                                                since: now.addingTimeInterval(-5 * 86_400), turn: "t")]
        let quieter = ProjectBoard.visitors(ProjectBoard.build(groups: groups, overlay: ProjectBoardOverlay(), records: records, live: live,
                                                               replies: staleReplies, notes: notes + extras, now: now), now: now)
        expect(quieter.map(\.id) == visitors.map(\.id),
               "Lark todos, questions older than the reply window and running own tasks stay off the door: \(quieter.map(\.id))")
        try PendingNote.validate(visitors)
        expect(true, "project visitors are valid notes")
        let start = ProjectBoard.startLink(task: "下线旧模型", project: projects[1])!
        let items = URLComponents(url: start, resolvingAgainstBaseURL: false)!.queryItems!
        expect(start.scheme == "claude" && start.host == "code" && start.path == "/new" && items.first { $0.name == "q" }?.value?.hasPrefix("【Train Pipeline 稳定性】下线旧模型") == true
               && items.first { $0.name == "folder" }?.value == "/w", "a task starts as a new Claude conversation, prefilled, in the project's folder")
        expect(ProjectBoard.coordinatorLink(for: projects[0]).map { $0.absoluteString.contains("q=") } == true, "a coordinator draft lists the project")
        expect(PendingNote.isProjectID("cg-0b1c2d3e-4f50-4a6b-8c7d-9e0f1a2b3c4d") && !PendingNote.isProjectID("cg-") && !PendingNote.isProjectID("x"),
               "project ids are the sidebar's own")
        var invalid = notes[0]; invalid.project = "../x"
        do { try PendingNote.validate([invalid]); expect(false, "a bad project id is rejected") } catch { expect(true, "") }

        // Inbox filing.
        let store = PendingNoteStore(url: FileManager.default.temporaryDirectory.appendingPathComponent("notes-\(UUID().uuidString).json"))
        let inbox = PendingNoteInbox(store: store)
        try inbox.add("新任务", project: launch)
        try inbox.add("没方向")
        expect(inbox.notes.map(\.project) == [launch, nil], "a task can be added straight into a project")
        try inbox.setProject(id: inbox.notes[1].id, to: al)
        try inbox.setProject(id: inbox.notes[0].id, to: nil)
        expect(inbox.notes.map(\.project) == [nil, al] && PendingNoteInbox(store: store).notes.map(\.project) == [nil, al], "filing is saved")

        // A started task stays the person's: it follows its conversation instead of vanishing.
        var startedNotes = notes
        startedNotes[0].session = "local_v3"
        let withStarted = ProjectBoard.build(groups: groups, overlay: ProjectBoardOverlay(), records: records, live: live, replies: replies,
                                             notes: startedNotes, now: now)
        let launchNow = withStarted[0].entries
        let startedEntry = launchNow.first { $0.noteID == "n1" }
        expect(launchNow.count == 1 && startedEntry?.id == "local_v3" && startedEntry?.title == "下线旧模型" && startedEntry?.isNote == false
               && startedEntry?.link?.absoluteString == "claude://code/continue?session=local_v3",
               "the task and its conversation are one line: the task's words, the conversation's state and link: \(launchNow.map(\.id))")
        var gone = startedNotes; gone[0].session = "local_missing"
        let fallback = ProjectBoard.build(groups: groups, overlay: ProjectBoardOverlay(), records: records, live: live, replies: replies,
                                          notes: gone, now: now)
        expect(fallback[0].entries.contains { $0.id == "n1" && $0.isNote } && fallback[0].entries.contains { $0.id == "local_v3" },
               "if its conversation disappears the task is still there")
        try PendingNote.validate(startedNotes)
        var badLink = notes[0]; badLink.session = "rm -rf"
        do { try PendingNote.validate([badLink]); expect(false, "a bad session link is rejected") } catch { expect(true, "") }
        let before = inbox.notes.count
        try inbox.setSession(id: inbox.notes[0].id, to: "local_abc")
        expect(PendingNoteInbox(store: store).notes[0].session == "local_abc" && PendingNoteInbox(store: store).notes.count == before,
               "linking a task keeps it on the list")

        print("PASS: \(checks) project board checks")
    }
}
