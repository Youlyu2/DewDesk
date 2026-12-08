import Foundation
import SQLite3
import Darwin

/// Read-only fallback for Codex desktop builds without the old local IPC
/// (removed in late 2026). Running and finished turns come from the session
/// logs Codex writes; approval waits are not logged, so they read as running.
final class CodexRolloutObserver: LiveSessionObserver {
    var onUpdate: ((CodexObservationResult) -> Void)?
    private let queue = DispatchQueue(label: "virtual-workplace.codex-rollout", qos: .utility)
    private let home: URL
    private let reader: CodexRolloutReader
    private var timer: DispatchSourceTimer?
    private var generation = 0
    private var lastResult: CodexObservationResult?

    /// A turn that has written nothing for this long is treated as stopped
    /// (Codex quit or crashed mid-turn without logging an ending).
    static let staleAfter: TimeInterval = 30 * 60
    /// Conversations untouched for longer than this are not considered.
    static let recentWindow: TimeInterval = 12 * 60 * 60

    init(home: URL? = nil) {
        if let home { self.home = home }
        else if let path = ProcessInfo.processInfo.environment["CODEX_HOME"], path.hasPrefix("/") {
            self.home = URL(fileURLWithPath: path, isDirectory: true)
        } else {
            let userHome = getpwuid(getuid()).flatMap { $0.pointee.pw_dir }.map { String(cString: $0) }
                ?? FileManager.default.homeDirectoryForCurrentUser.path
            self.home = URL(fileURLWithPath: userHome).appendingPathComponent(".codex", isDirectory: true)
        }
        reader = CodexRolloutReader(home: self.home)
    }
    deinit { timer?.cancel() }

    func start() {
        guard timer == nil else { return }
        generation += 1
        let current = generation
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 2, leeway: .milliseconds(250))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let result = autoreleasepool { self.scan(now: Date()) }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == current, self.timer != nil else { return }
                self.onUpdate?(result)
            }
        }
        self.timer = timer
        timer.resume()
    }

    func stop() {
        generation += 1
        timer?.cancel(); timer = nil
    }

    /// Maps one conversation's log to the observer shape; nil hides it.
    static func session(id: String, title: String, observation: CodexRolloutObservation?,
                        modified: Date, now: Date) -> CodexObservedSession? {
        guard let observation else { return nil }
        var session = CodexObservedSession(id: id, title: title, runtimeType: "idle", activeFlags: [])
        session.executionDetails = observation.details
        session.startedAt = observation.startedAt
        if let outcome = observation.outcome {
            session.turnStatus = outcome == "task_complete" ? "completed" : outcome == "turn_failed" ? "failed" : "interrupted"
        } else if let details = observation.details, details.phase != .idle,
                  now.timeIntervalSince(max(modified, details.updatedAt)) < staleAfter {
            session.runtimeType = "active"
        }
        return session
    }

    private func scan(now: Date) -> CodexObservationResult {
        guard Self.desktopIsRunning() else {
            return CodexObservationResult(sessions: [], isConnected: false,
                                          message: "未连接本机 Codex，请先打开 Codex 桌面应用")
        }
        guard let candidates = readCandidates() else {
            return CodexObservationResult(sessions: [], isConnected: false, message: "无法读取本机 Codex 会话索引")
        }
        var sessions: [CodexObservedSession] = []
        var kept: Set<String> = []
        for candidate in candidates {
            var info = stat()
            guard stat(candidate.path, &info) == 0 else { continue }
            let modified = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec))
            guard now.timeIntervalSince(modified) < Self.recentWindow else { continue }
            kept.insert(candidate.id)
            if let session = Self.session(id: candidate.id, title: candidate.title,
                                          observation: reader.read(threadID: candidate.id, at: candidate.path),
                                          modified: modified, now: now) {
                sessions.append(session)
            }
        }
        reader.retain(threadIDs: kept)
        return CodexObservationResult(sessions: sessions, isConnected: true, message: "已连接本机 Codex（读取会话记录）")
    }

    private func readCandidates() -> [(id: String, title: String, path: String)]? {
        var db: OpaquePointer?
        let path = home.appendingPathComponent("state_5.sqlite").path
        if sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) != SQLITE_OK
            || sqlite3_exec(db, "SELECT 1 FROM threads LIMIT 0", nil, nil, nil) != SQLITE_OK {
            // A WAL database that no process holds open has no shared-memory
            // file, and a read-only connection may not create one. Read the
            // file as it stands instead, without writing next to it.
            if db != nil { sqlite3_close(db); db = nil }
            var allowed = CharacterSet.urlPathAllowed; allowed.remove(charactersIn: "?#")
            guard let escaped = path.addingPercentEncoding(withAllowedCharacters: allowed),
                  sqlite3_open_v2("file:\(escaped)?immutable=1", &db,
                                  SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_URI, nil) == SQLITE_OK else {
                if db != nil { sqlite3_close(db) }
                return nil
            }
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 250)
        let sql = """
        SELECT id, COALESCE(NULLIF(name,''),NULLIF(title,''),'Codex 会话'), rollout_path FROM threads
        WHERE archived = 0 AND (agent_path IS NULL OR agent_path = '')
        AND source NOT LIKE '%subagent%' AND source NOT LIKE '%subAgent%' AND rollout_path IS NOT NULL
        ORDER BY COALESCE(recency_at_ms,updated_at_ms,updated_at*1000) DESC LIMIT 40
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        var result: [(id: String, title: String, path: String)] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let id = sqlite3_column_text(statement, 0), let title = sqlite3_column_text(statement, 1),
                  let rollout = sqlite3_column_text(statement, 2) else { continue }
            result.append((String(cString: id), String(cString: title), String(cString: rollout)))
        }
        return result
    }

    /// The desktop app's own executable, owned by this user.
    static func desktopIsRunning() -> Bool {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return false }
        var pids = [pid_t](repeating: 0, count: Int(count) + 64)
        let filled = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard filled > 0 else { return false }
        var buffer = [CChar](repeating: 0, count: 4096)
        for pid in pids.prefix(Int(filled)) where pid > 0 {
            guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { continue }
            let path = String(cString: buffer)
            if path.hasSuffix("/Codex.app/Contents/MacOS/ChatGPT") || path.hasSuffix("/Codex.app/Contents/MacOS/Codex") {
                return true
            }
        }
        return false
    }
}

/// Uses the desktop IPC when the installed Codex still offers it, otherwise
/// the session-log fallback. Switches back as soon as IPC connects again.
final class CodexAutoObserver: LiveSessionObserver {
    var onUpdate: ((CodexObservationResult) -> Void)?
    private let primary: LiveSessionObserver
    private let fallback: LiveSessionObserver
    private var usingFallback = false

    init(primary: LiveSessionObserver = CodexDesktopObserver(), fallback: LiveSessionObserver = CodexRolloutObserver()) {
        self.primary = primary; self.fallback = fallback
    }

    func start() {
        primary.onUpdate = { [weak self] result in
            guard let self else { return }
            if result.isConnected {
                if self.usingFallback { self.usingFallback = false; self.fallback.stop() }
                self.onUpdate?(result)
            } else if !self.usingFallback {
                self.usingFallback = true
                self.fallback.start()
            }
        }
        fallback.onUpdate = { [weak self] result in
            guard let self, self.usingFallback else { return }
            self.onUpdate?(result)
        }
        primary.start()
    }

    func stop() {
        primary.stop(); fallback.stop(); usingFallback = false
    }
}
