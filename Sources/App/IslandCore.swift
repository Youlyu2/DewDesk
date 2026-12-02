import Foundation

// 刘海岛（Island）: the part of Dewdesk that took over from CodeIsland.
//
// Claude Code and Codex run `dewdesk-bridge` from their hooks. The bridge
// forwards each hook event over a Unix socket to the app; for a permission
// request it waits until the user answers on the island (or in the tool
// itself, whichever comes first). This file is the Foundation-only core:
// event parsing, the per-session state machine, the answers the agents read,
// and the hook-config edits. The socket, the panel and the app glue live in
// IslandServer.swift, IslandPanel.swift and IslandController.swift.

enum IslandSource: String, Codable, CaseIterable {
    case claude, codex
    var label: String { self == .claude ? "Claude" : "Codex" }
}

struct IslandQuestion: Equatable {
    struct Option: Equatable { var label: String; var detail: String? }
    var question: String
    var header: String?
    var options: [Option]
    var multiSelect: Bool
}

/// One hook event as the bridge forwarded it: the agent's own payload plus
/// the `_`-prefixed facts the bridge added (source, agent process, terminal).
struct IslandEvent {
    let raw: [String: Any]
    let name: String
    let source: IslandSource
    let sessionID: String

    init?(json: [String: Any]) {
        guard let name = json["hook_event_name"] as? String, !name.isEmpty,
              let sessionID = json["session_id"] as? String, IslandEvent.isSafeID(sessionID) else { return nil }
        raw = json
        self.name = name
        self.sessionID = sessionID
        source = (json["_source"] as? String).flatMap(IslandSource.init(rawValue:)) ?? .claude
    }

    init?(data: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        self.init(json: object)
    }

    static func isSafeID(_ value: String) -> Bool {
        (1...160).contains(value.utf8.count) && value.unicodeScalars.allSatisfy {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "-_.:".unicodeScalars.contains($0))
        }
    }

    var sessionKey: String { "\(source.rawValue):\(sessionID)" }
    /// Only a permission request holds the hook open for an answer.
    var waitsForAnswer: Bool { name == "PermissionRequest" }
    var cwd: String? { string("cwd") }
    var toolName: String? { string("tool_name") }
    var toolInput: [String: Any] { raw["tool_input"] as? [String: Any] ?? [:] }
    /// A subagent's events carry its id; they belong to the parent session.
    var agentID: String? { string("agent_id") }
    var agentPID: Int32? { (raw["_agent_pid"] as? NSNumber).map { $0.int32Value }.flatMap { $0 > 1 ? $0 : nil } }
    var termBundle: String? { string("_term_bundle") }
    var termProgram: String? { string("_term_program") }
    var itermSession: String? { string("_iterm_session") }
    var tty: String? { string("_tty") }
    var tmuxPane: String? { string("_tmux_pane") }

    func string(_ key: String) -> String? {
        guard let value = raw[key] as? String else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// AskUserQuestion's questions, when this permission request is one.
    var questions: [IslandQuestion]? {
        guard toolName == "AskUserQuestion", let list = toolInput["questions"] as? [[String: Any]] else { return nil }
        let parsed: [IslandQuestion] = list.compactMap { item in
            guard let question = item["question"] as? String, !question.isEmpty else { return nil }
            let options: [IslandQuestion.Option] = (item["options"] as? [Any] ?? []).compactMap { option in
                if let label = option as? String { return .init(label: label, detail: nil) }
                guard let row = option as? [String: Any], let label = row["label"] as? String else { return nil }
                return .init(label: label, detail: row["description"] as? String)
            }
            return IslandQuestion(question: question, header: item["header"] as? String, options: options,
                                  multiSelect: item["multiSelect"] as? Bool ?? false)
        }
        return parsed.isEmpty ? nil : parsed
    }
}

struct IslandSession: Identifiable, Equatable {
    enum Status: String { case idle, running, waiting, completed, failed }
    let id: String
    var source: IslandSource
    var sessionID: String
    var cwd: String?
    var title: String?
    var firstPrompt: String?
    var status: Status = .idle
    var tool: String?
    var toolDetail: String?
    var lastPrompt: String?
    var lastMessage: String?
    var updatedAt: Date
    var turnStartedAt: Date?
    var agentPID: Int32?
    var termBundle: String?
    var termProgram: String?
    var itermSession: String?
    var tty: String?
    var tmuxPane: String?
    /// The Claude desktop session (`local_…`) this CLI session runs under.
    var hostSessionID: String?
    /// The git branch of `cwd`, when it is a checkout.
    var branch: String?
    /// Codex keeps no "always" of its own mid-session: the island answers
    /// the same tool (and command head) itself.
    var alwaysAllowed: Set<String> = []

    var projectName: String {
        guard let cwd, !cwd.isEmpty else { return source.label }
        return (cwd as NSString).lastPathComponent
    }

    var displayTitle: String {
        if let title, !title.isEmpty { return title }
        if let firstPrompt, !firstPrompt.isEmpty { return firstPrompt }
        return "\(projectName) · \(source.label)"
    }

    var needsAttention: Bool { status == .waiting || status == .failed }
}

struct IslandRequest: Identifiable {
    enum Kind { case permission, question([IslandQuestion]) }
    let id: UUID
    let sessionKey: String
    let source: IslandSource
    let toolName: String
    let summary: String
    let detail: String?
    let kind: Kind
    let receivedAt: Date
    let isSubagent: Bool
    /// The request's own payload, kept to build the answer.
    let toolInput: [String: Any]
    let suggestions: [[String: Any]]

    var isQuestion: Bool { if case .question = kind { return true } else { return false } }
}

enum IslandDecision: Equatable {
    case allow
    case allowAlways
    case deny
    case answer([String: String])
    /// Close the card and leave the decision to the agent's own prompt.
    case passThrough
}

enum IslandSignal: Equatable {
    case completed(String)
    case failed(String)
    case attention(String)
}

final class IslandStore {
    private(set) var sessions: [String: IslandSession] = [:]
    private(set) var requests: [IslandRequest] = []
    var autoApprove: Set<String>
    static let staleAfter: TimeInterval = 6 * 3600

    init(autoApprove: Set<String> = []) { self.autoApprove = autoApprove }

    /// What the server should do with the event's connection.
    enum Outcome: Equatable {
        /// Close it without an answer (an observing event, or one the agent decides).
        case close
        /// Answer at once (auto-approved, or covered by an earlier "always").
        case reply(Data)
        /// Keep it open until the user answers the card with this id.
        case hold(UUID)
    }

    /// Sessions in the order the island lists them: those that need the user
    /// first, then work in progress, then the most recently active.
    var orderedSessions: [IslandSession] {
        func rank(_ session: IslandSession) -> Int {
            if requests.contains(where: { $0.sessionKey == session.id }) { return 0 }
            switch session.status {
            case .waiting, .failed: return 1
            case .running: return 2
            case .completed: return 3
            case .idle: return 4
            }
        }
        return sessions.values.sorted {
            let (a, b) = (rank($0), rank($1))
            return a != b ? a < b : $0.updatedAt > $1.updatedAt
        }
    }

    var runningCount: Int { sessions.values.filter { $0.status == .running }.count }
    var attentionCount: Int {
        let waiting = Set(sessions.values.filter(\.needsAttention).map(\.id))
        return waiting.union(requests.map(\.sessionKey)).count
    }

    func session(_ key: String) -> IslandSession? { sessions[key] }
    func request(_ id: UUID) -> IslandRequest? { requests.first { $0.id == id } }

    /// Updates details that come from outside the hook payload (desktop title, host session).
    /// Sets the branch of every session working in `cwd`.
    func annotate(cwd: String, branch: String) {
        for (key, session) in sessions where session.cwd == cwd { annotate(key, branch: branch) }
    }

    func annotate(_ key: String, title: String? = nil, hostSessionID: String? = nil, branch: String? = nil) {
        guard var session = sessions[key] else { return }
        if let branch { session.branch = branch.isEmpty ? nil : branch }
        if let title, !title.isEmpty { session.title = title }
        if let hostSessionID { session.hostSessionID = hostSessionID }
        sessions[key] = session
    }

    @discardableResult
    func apply(_ event: IslandEvent, now: Date = Date()) -> (Outcome, [IslandSignal]) {
        let key = event.sessionKey
        if event.name == "SessionEnd" {
            sessions[key] = nil
            requests.removeAll { $0.sessionKey == key }
            return (.close, [])
        }
        var session = sessions[key] ?? IslandSession(id: key, source: event.source, sessionID: event.sessionID, updatedAt: now)
        session.updatedAt = now
        if let cwd = event.cwd { session.cwd = cwd }
        if let pid = event.agentPID { session.agentPID = pid }
        if let value = event.termBundle { session.termBundle = value }
        if let value = event.termProgram { session.termProgram = value }
        if let value = event.itermSession { session.itermSession = value }
        if let value = event.tty { session.tty = value }
        if let value = event.tmuxPane { session.tmuxPane = value }
        if let title = event.string("session_title") { session.title = IslandText.line(title, 120) }
        let subagent = event.agentID != nil
        var outcome = Outcome.close
        var signals: [IslandSignal] = []

        switch event.name {
        case "SessionStart":
            if event.string("source") != "compact" || ![.running, .waiting].contains(session.status) {
                session.status = .idle
                session.tool = nil
                session.toolDetail = nil
            }
        case "UserPromptSubmit":
            let prompt = event.string("prompt").map { IslandText.line($0, 200) }
            // A cross-session note or a slash command is not what the session is about.
            if let prompt, !prompt.hasPrefix("<") {
                session.lastPrompt = prompt
                if session.firstPrompt == nil { session.firstPrompt = IslandText.line(prompt, 60) }
            }
            session.status = .running
            session.tool = nil
            session.toolDetail = nil
            session.turnStartedAt = now
            session.lastMessage = nil
        case "PreToolUse":
            session.status = .running
            if !subagent || session.tool == nil {
                session.tool = event.toolName
                session.toolDetail = event.toolName.map { IslandText.summary(tool: $0, input: event.toolInput).summary }
            }
        case "PostToolUse", "PostToolUseFailure":
            if event.raw["is_interrupt"] as? Bool == true {
                session.status = .idle
            } else if session.status != .waiting || !requests.contains(where: { $0.sessionKey == key }) {
                session.status = .running
            }
            if !subagent { session.tool = nil; session.toolDetail = nil }
        case "PermissionRequest":
            let tool = event.toolName ?? "工具"
            if autoApprove.contains(tool) {
                outcome = .reply(IslandAnswers.allow())
                session.status = .running
            } else if event.source == .codex, session.alwaysAllowed.contains(IslandAnswers.codexAlwaysKey(tool: tool, input: event.toolInput)) {
                outcome = .reply(IslandAnswers.allow())
                session.status = .running
            } else {
                let text = IslandText.summary(tool: tool, input: event.toolInput)
                let request = IslandRequest(
                    id: UUID(), sessionKey: key, source: event.source, toolName: tool,
                    summary: text.summary, detail: text.detail,
                    kind: event.questions.map { .question($0) } ?? .permission,
                    receivedAt: now, isSubagent: subagent, toolInput: event.toolInput,
                    suggestions: event.raw["permission_suggestions"] as? [[String: Any]] ?? [])
                requests.append(request)
                session.status = .waiting
                session.tool = tool
                session.toolDetail = text.summary
                outcome = .hold(request.id)
                signals.append(.attention(key))
            }
        case "Notification":
            switch event.string("notification_type") {
            case "permission_prompt", "elicitation_dialog", "agent_needs_input":
                if session.status != .waiting { signals.append(.attention(key)) }
                session.status = .waiting
            default:
                break
            }
        case "Stop":
            if subagent { break }
            if let message = event.string("last_assistant_message") { session.lastMessage = IslandText.paragraph(message, 600) }
            requests.removeAll { $0.sessionKey == key }
            session.tool = nil
            session.toolDetail = nil
            if IslandText.hasActiveBackground(event.raw["background_tasks"]) {
                session.status = .running
            } else {
                session.status = .completed
                signals.append(.completed(key))
            }
        case "StopFailure":
            if subagent { break }
            session.status = .failed
            session.tool = nil
            session.lastMessage = event.string("error").map { IslandText.paragraph($0, 300) } ?? session.lastMessage
            signals.append(.failed(key))
        default:
            break
        }
        sessions[key] = session
        return (outcome, signals)
    }

    /// Removes the card and returns what the hook prints (nil: print nothing).
    func resolve(_ id: UUID, with decision: IslandDecision) -> Data? {
        guard let index = requests.firstIndex(where: { $0.id == id }) else { return nil }
        let request = requests.remove(at: index)
        let answer = IslandAnswers.answer(for: decision, request: request)
        if decision == .allowAlways, request.source == .codex {
            sessions[request.sessionKey]?.alwaysAllowed.insert(IslandAnswers.codexAlwaysKey(tool: request.toolName, input: request.toolInput))
        }
        // An "always" covers the same session's requests already waiting behind it.
        if decision == .allowAlways {
            let covered = requests.filter { $0.sessionKey == request.sessionKey && $0.toolName == request.toolName && !$0.isQuestion }
            requests.removeAll { r in covered.contains { $0.id == r.id } }
            coveredByAlways = covered.map(\.id)
        } else {
            coveredByAlways = []
        }
        if var session = sessions[request.sessionKey], !requests.contains(where: { $0.sessionKey == request.sessionKey }) {
            // Passed back to the agent: it is still waiting, in its own window.
            session.status = decision == .passThrough ? .waiting : .running
            sessions[request.sessionKey] = session
        }
        return answer
    }

    /// Requests a resolve with "always" also answered (each gets a plain allow).
    private(set) var coveredByAlways: [UUID] = []

    /// The hook went away: answered in the tool itself, or the session stopped.
    func cancel(_ id: UUID) {
        guard let index = requests.firstIndex(where: { $0.id == id }) else { return }
        let request = requests.remove(at: index)
        if var session = sessions[request.sessionKey], session.status == .waiting,
           !requests.contains(where: { $0.sessionKey == request.sessionKey }) {
            session.status = .running
            sessions[request.sessionKey] = session
        }
    }

    /// Drops sessions whose agent process is gone or that went quiet long ago.
    func prune(now: Date = Date(), isAlive: (Int32) -> Bool) {
        for (key, session) in sessions {
            let dead = session.agentPID.map { !isAlive($0) } ?? false
            let stale = now.timeIntervalSince(session.updatedAt) > Self.staleAfter
            if (dead || stale) && !requests.contains(where: { $0.sessionKey == key }) { sessions[key] = nil }
        }
    }

    func clearFinished() {
        for (key, session) in sessions where [.completed, .idle, .failed].contains(session.status)
            && !requests.contains(where: { $0.sessionKey == key }) {
            sessions[key] = nil
        }
    }
}

// MARK: - Answers the agents read

enum IslandAnswers {
    static let denyMessage = "用户在 Dewdesk 中拒绝了这次操作"

    static func allow() -> Data { encode(["behavior": "allow"]) }

    static func answer(for decision: IslandDecision, request: IslandRequest) -> Data? {
        switch decision {
        case .allow: return allow()
        case .deny: return encode(["behavior": "deny", "message": denyMessage])
        case .passThrough: return nil
        case .allowAlways:
            guard request.source == .claude else { return allow() }
            return encode(["behavior": "allow", "updatedPermissions": alwaysRules(for: request)])
        case .answer(let answers):
            var input = request.toolInput
            // Claude Code maps `questions` in the tool result; it must stay.
            input["questions"] = request.toolInput["questions"] ?? []
            input["answers"] = answers
            return encode(["behavior": "allow", "updatedInput": input])
        }
    }

    /// "Always" as Claude Code's own dialog offers it (its suggestions), held
    /// for this session only; without suggestions, a rule for the whole tool.
    static func alwaysRules(for request: IslandRequest) -> [[String: Any]] {
        let suggested = request.suggestions.filter { ($0["type"] as? String) == "addRules" }
        if !suggested.isEmpty {
            return suggested.map { var rule = $0; rule["destination"] = "session"; return rule }
        }
        var rule: [String: Any] = ["toolName": request.toolName]
        // An MCP tool takes no rule content: `mcp__x__y(*)` would never match.
        if !request.toolName.hasPrefix("mcp__") { rule["ruleContent"] = "*" }
        return [["type": "addRules", "rules": [rule], "behavior": "allow", "destination": "session"]]
    }

    static func codexAlwaysKey(tool: String, input: [String: Any]) -> String {
        let head = IslandText.command(in: input)?.split(separator: " ").first.map(String.init) ?? ""
        return head.isEmpty ? tool : "\(tool) \(head)"
    }

    private static func encode(_ decision: [String: Any]) -> Data {
        let object: [String: Any] = ["hookSpecificOutput": ["hookEventName": "PermissionRequest", "decision": decision]]
        return (try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])) ?? Data("{}".utf8)
    }
}

// MARK: - Text

enum IslandText {
    static func clean(_ value: String) -> String {
        String(value.unicodeScalars.filter { $0.value >= 32 && $0.value != 127 || $0 == "\n" || $0 == "\t" })
    }

    static func line(_ value: String, _ maximum: Int) -> String {
        let single = clean(value).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return single.count > maximum ? String(single.prefix(maximum - 1)) + "…" : single
    }

    static func paragraph(_ value: String, _ maximum: Int) -> String {
        let text = clean(value).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.count > maximum ? String(text.prefix(maximum - 1)) + "…" : text
    }

    static func command(in input: [String: Any]) -> String? {
        if let command = input["command"] as? String { return command }
        if let parts = input["command"] as? [String] {
            // Codex wraps shell commands as ["bash", "-lc", "…"].
            if parts.count == 3, ["bash", "zsh", "sh"].contains((parts[0] as NSString).lastPathComponent), parts[1].hasPrefix("-") {
                return parts[2]
            }
            return parts.joined(separator: " ")
        }
        return nil
    }

    static func shortPath(_ path: String) -> String {
        let home = NSHomeDirectory()
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }

    /// One line for the session row and a longer body for the card.
    static func summary(tool: String, input: [String: Any]) -> (summary: String, detail: String?) {
        if let command = command(in: input) {
            return (line(command, 160), paragraph(command, 1200) + ((input["description"] as? String).map { "\n# " + $0 } ?? ""))
        }
        if let path = (input["file_path"] ?? input["path"] ?? input["notebook_path"]) as? String {
            let short = shortPath(path)
            var detail = short
            if let old = input["old_string"] as? String, let new = input["new_string"] as? String {
                detail += "\n- " + paragraph(old, 400).replacingOccurrences(of: "\n", with: "\n- ")
                detail += "\n+ " + paragraph(new, 400).replacingOccurrences(of: "\n", with: "\n+ ")
            } else if let content = input["content"] as? String {
                detail += "\n" + paragraph(content, 600)
            }
            return (short, detail)
        }
        if let url = input["url"] as? String { return (line(url, 160), (input["prompt"] as? String).map { url + "\n" + paragraph($0, 400) }) }
        if let query = input["query"] as? String { return (line(query, 160), nil) }
        if let plan = input["plan"] as? String { return ("计划待批准", paragraph(plan, 1200)) }
        if let questions = input["questions"] as? [[String: Any]], let first = questions.first?["question"] as? String {
            return (line(first, 160), nil)
        }
        if input.isEmpty { return (tool, nil) }
        let json = (try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys, .withoutEscapingSlashes]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? ""
        return (line(json, 160), paragraph(json, 800))
    }

    static func hasActiveBackground(_ value: Any?) -> Bool {
        guard let list = value as? [Any], !list.isEmpty else { return false }
        let done: Set<String> = ["completed", "complete", "failed", "stopped", "finished", "done", "cancelled", "canceled"]
        return list.contains { item in
            guard let row = item as? [String: Any], let status = row["status"] as? String else { return true }
            return !done.contains(status)
        }
    }

    /// The app a terminal session runs in, from `TERM_PROGRAM`.
    static func terminalBundle(forProgram program: String?) -> String? {
        switch program {
        case "iTerm.app": return "com.googlecode.iterm2"
        case "Apple_Terminal": return "com.apple.Terminal"
        case "vscode": return "com.microsoft.VSCode"
        case "ghostty": return "com.mitchellh.ghostty"
        case "WarpTerminal": return "dev.warp.Warp-Stable"
        default: return nil
        }
    }

    static func toolLabel(_ tool: String) -> String {
        guard tool.hasPrefix("mcp__") else { return tool }
        let parts = tool.dropFirst(5).components(separatedBy: "__")
        return parts.count >= 2 ? "\(parts[0]) · \(parts.dropFirst().joined(separator: "__"))" : tool
    }

    static func elapsed(since date: Date, now: Date = Date()) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        if seconds < 60 { return "\(seconds)秒" }
        if seconds < 3600 { return "\(seconds / 60)分" }
        return "\(seconds / 3600)时\(seconds % 3600 / 60)分"
    }
}

// MARK: - Hook configuration

/// Edits Claude Code's settings.json and Codex's hooks.json. Every edit keeps
/// what is not Dewdesk's; CodeIsland's entries are only removed on request.
enum IslandHooks {
    static let bridgeName = "dewdesk-bridge"
    static let claudeEvents: [(String, Int)] = [
        ("SessionStart", 5), ("SessionEnd", 5), ("UserPromptSubmit", 5), ("PreToolUse", 5),
        ("PostToolUse", 5), ("PostToolUseFailure", 5), ("PermissionRequest", 86400),
        ("Notification", 5), ("Stop", 5), ("StopFailure", 5),
    ]
    static let codexEvents: [(String, Int)] = [
        ("SessionStart", 5), ("SessionEnd", 3), ("UserPromptSubmit", 5), ("PreToolUse", 5),
        ("PostToolUse", 5), ("PermissionRequest", 86400), ("Stop", 5),
    ]

    static func command(bridge: String, source: IslandSource) -> String {
        "'\(bridge.replacingOccurrences(of: "'", with: "'\\''"))' --source \(source.rawValue)"
    }

    /// Dewdesk's own entries, including the older telemetry hook it once installed.
    static func isDewdesk(_ command: String) -> Bool {
        command.contains(bridgeName) || command.contains("workplace-claude-hook.py")
    }

    static func isCodeIsland(_ command: String) -> Bool {
        command.contains("/.codeisland/") || command.contains("codeisland-bridge") || command.contains("codeisland-hook")
    }

    struct Status: Equatable {
        var dewdesk = false
        var codeIsland = false
        var staleDewdesk = false
    }

    static func status(of settings: [String: Any], bridge: String, source: IslandSource) -> Status {
        var status = Status()
        let wanted = command(bridge: bridge, source: source)
        var current = Set<String>()
        for command in commands(in: settings) {
            if command == wanted { current.insert(command) }
            if isDewdesk(command) && command != wanted { status.staleDewdesk = true }
            if isCodeIsland(command) { status.codeIsland = true }
        }
        status.dewdesk = !current.isEmpty
        return status
    }

    static func commands(in settings: [String: Any]) -> [String] {
        guard let hooks = settings["hooks"] as? [String: Any] else { return [] }
        return hooks.values.flatMap { value -> [String] in
            (value as? [[String: Any]] ?? []).flatMap { group in
                (group["hooks"] as? [[String: Any]] ?? []).compactMap { $0["command"] as? String }
            }
        }
    }

    /// Removes every hook whose command matches; drops groups and events left empty.
    static func removing(from settings: [String: Any], where matches: (String) -> Bool) -> (settings: [String: Any], removed: Int) {
        guard var hooks = settings["hooks"] as? [String: Any] else { return (settings, 0) }
        var removed = 0
        for (event, value) in hooks {
            guard let groups = value as? [[String: Any]] else { continue }
            var kept: [[String: Any]] = []
            for var group in groups {
                guard let entries = group["hooks"] as? [[String: Any]] else { kept.append(group); continue }
                let remaining = entries.filter { entry in
                    guard let command = entry["command"] as? String, matches(command) else { return true }
                    removed += 1
                    return false
                }
                if remaining.isEmpty && !entries.isEmpty { continue }
                group["hooks"] = remaining
                kept.append(group)
            }
            hooks[event] = kept.isEmpty ? nil : kept
        }
        var result = settings
        result["hooks"] = hooks
        return (result, removed)
    }

    /// Settings with exactly one current Dewdesk hook per event.
    static func installing(into settings: [String: Any], bridge: String, source: IslandSource) -> [String: Any] {
        var result = removing(from: settings, where: isDewdesk).settings
        var hooks = result["hooks"] as? [String: Any] ?? [:]
        let command = command(bridge: bridge, source: source)
        for (event, timeout) in source == .claude ? claudeEvents : codexEvents {
            var groups = hooks[event] as? [[String: Any]] ?? []
            groups.append(["hooks": [["type": "command", "command": command, "timeout": timeout]]])
            hooks[event] = groups
        }
        result["hooks"] = hooks
        return result
    }
}

/// Island preferences, stored next to the other Dewdesk state.
struct IslandPreferences: Codable, Equatable {
    var showsIsland = true
    var playsSounds = true
    var autoApprove: [String] = IslandPreferences.defaultAutoApprove
    /// The display to sit on (its UUID); nil follows the built-in screen.
    var displayID: String?

    static let defaultAutoApprove = ["EnterPlanMode", "TaskCreate", "TaskGet", "TaskList", "TaskOutput",
                                     "TaskStop", "TaskUpdate", "TodoRead", "TodoWrite"]

    /// CodeIsland's own list, when it was set up on this Mac.
    static func importedFromCodeIsland(_ defaults: UserDefaults? = UserDefaults(suiteName: "com.codeisland.app")) -> IslandPreferences {
        var value = IslandPreferences()
        if let list = defaults?.string(forKey: "autoApproveTools") {
            value.autoApprove = list.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        if let sounds = defaults?.object(forKey: "soundEnabled") as? Bool { value.playsSounds = sounds }
        return value
    }

    static func load(from url: URL) -> IslandPreferences {
        if let data = try? Data(contentsOf: url), let value = try? JSONDecoder().decode(IslandPreferences.self, from: data) {
            return value
        }
        return importedFromCodeIsland()
    }

    func save(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: url, options: .atomic)
    }
}

/// Reads small files without ever waiting on a FIFO or device: opened
/// non-blocking, only regular files, size-capped. (A path on a hung mount can
/// still block in `open`; callers keep such reads off the main thread.)
enum IslandFile {
    static func read(_ path: String, limit: Int) -> Data? {
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size <= limit else { return nil }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while data.count <= limit {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count < 0 { if errno == EINTR { continue }; return nil }
            if count == 0 { break }
            data.append(contentsOf: buffer[..<count])
        }
        return data.count <= limit ? data : nil
    }

    static func text(_ path: String, limit: Int = 4096) -> String? {
        read(path, limit: limit).flatMap { String(data: $0, encoding: .utf8) }
    }

    enum Kind { case none, file, directory, other }
    static func kind(_ path: String) -> Kind {
        var info = stat()
        guard stat(path, &info) == 0 else { return .none }
        switch info.st_mode & S_IFMT {
        case S_IFREG: return .file
        case S_IFDIR: return .directory
        default: return .other
        }
    }
}

/// Finds the Claude desktop session a CLI session runs under, its title, and
/// whether it was started by an SDK (a plugin's background run, not the user's).
struct ClaudeSessionDirectory {
    var claudeHome = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude", isDirectory: true)
    var desktopSessions = URL(fileURLWithPath: NSHomeDirectory())
        .appendingPathComponent("Library/Application Support/Claude/claude-code-sessions", isDirectory: true)

    struct Info: Equatable { var hostSessionID: String?; var title: String?; var isSDK: Bool }

    func info(agentPID: Int32?, cliSessionID: String) -> Info {
        var info = registry(agentPID: agentPID, cliSessionID: cliSessionID)
        if let host = info.hostSessionID, let title = desktopTitle(hostSessionID: host) { info.title = title }
        return info
    }

    /// Only Claude Code's own small process record: cheap enough to read
    /// while an event waits. The desktop title is `desktopTitle`, read later.
    func registry(agentPID: Int32?, cliSessionID: String) -> Info {
        var info = Info(hostSessionID: nil, title: nil, isSDK: false)
        if let pid = agentPID,
           let data = IslandFile.read(claudeHome.appendingPathComponent("sessions/\(pid).json").path, limit: 256 * 1024),
           let row = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           row["sessionId"] as? String == cliSessionID {
            info.isSDK = (row["entrypoint"] as? String)?.hasPrefix("sdk") == true
            if let host = row["hostSessionId"] as? String, host.hasPrefix("local_") { info.hostSessionID = host }
            if row["nameSource"] as? String != "derived", let name = row["name"] as? String, !name.isEmpty {
                info.title = IslandText.line(name, 120)
            }
        }
        return info
    }

    /// The title the desktop app shows for its session `local_…`.
    func desktopTitle(hostSessionID: String) -> String? {
        let manager = FileManager.default
        guard let accounts = try? manager.contentsOfDirectory(at: desktopSessions, includingPropertiesForKeys: nil) else { return nil }
        for account in accounts {
            for organisation in (try? manager.contentsOfDirectory(at: account, includingPropertiesForKeys: nil)) ?? [] {
                if let row = Self.row(organisation.appendingPathComponent("\(hostSessionID).json")),
                   let title = row["title"] as? String, !title.isEmpty {
                    return IslandText.line(title, 120)
                }
            }
        }
        return nil
    }

    private static func row(_ url: URL) -> [String: Any]? {
        guard let data = IslandFile.read(url.path, limit: 8_000_000) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
}

/// The branch a working folder is on, read from `.git/HEAD` (worktrees included).
enum IslandGit {
    static func branch(at path: String) -> String? {
        var folder = URL(fileURLWithPath: path, isDirectory: true)
        for _ in 0..<12 {
            let dotGit = folder.appendingPathComponent(".git")
            let kind = IslandFile.kind(dotGit.path)
            if kind == .file || kind == .directory {
                var gitDir = dotGit
                if kind == .file {
                    // A worktree: ".git" is a file naming the real git directory.
                    guard let text = IslandFile.text(dotGit.path),
                          let line = text.split(separator: "\n").first(where: { $0.hasPrefix("gitdir:") }) else { return nil }
                    let target = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
                    gitDir = target.hasPrefix("/") ? URL(fileURLWithPath: target) : folder.appendingPathComponent(target)
                }
                guard let head = IslandFile.text(gitDir.appendingPathComponent("HEAD").path)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
                if head.hasPrefix("ref: refs/heads/") { return String(head.dropFirst("ref: refs/heads/".count)) }
                return head.count >= 7 ? String(head.prefix(7)) : nil
            }
            let parent = folder.deletingLastPathComponent()
            if parent.path == folder.path { break }
            folder = parent
        }
        return nil
    }
}
