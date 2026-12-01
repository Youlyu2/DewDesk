import Foundation

/// A remote development machine the person reaches over SSH with their own
/// keys or tickets. Dewdesk never stores a password and never asks for one.
struct DevMachine: Codable, Equatable {
    var name: String
    /// `user@host` or a Host alias from `~/.ssh/config`.
    var ssh: String
    var port: Int? = nil
    /// When true, a machine with no Claude session gets one started in tmux.
    var keepAlive: Bool? = nil

    /// Nothing that ssh could read as an option or a command.
    var isValid: Bool {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-@"))
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, name.count <= 60,
              (1...255).contains(ssh.utf8.count), !ssh.hasPrefix("-"), !ssh.hasPrefix("@"), !ssh.hasSuffix("@"),
              ssh.unicodeScalars.allSatisfy({ $0.isASCII && allowed.contains($0) }),
              ssh.filter({ $0 == "@" }).count <= 1 else { return false }
        return port.map { (1...65_535).contains($0) } ?? true
    }
}

struct DevMachineHealth: Equatable {
    enum Level: Equatable { case ok, idle, down }
    var checkedAt: Date
    var reachable = false
    var error: String? = nil
    var claude: String? = nil
    var loggedIn: Bool? = nil
    var loginExpires: Date? = nil
    /// Claude Code processes alive on the machine.
    var sessions: Int? = nil
    /// The tmux session Dewdesk starts is present.
    var keeper = false
    var hasTmux = true
    var diskPercent: Int? = nil
    /// What the last attempt to start a session did, if one was made.
    var startNote: String? = nil

    var level: Level {
        guard reachable, claude != nil, loggedIn != false else { return .down }
        return (sessions ?? 0) > 0 ? .ok : .idle
    }

    var summary: String {
        guard reachable else { return "连不上：\(error ?? "没有回应")" }
        guard claude != nil else { return "没有装 Claude Code" }
        if loggedIn == false { return "Claude 没有登录" }
        let count = sessions ?? 0
        return count > 0 ? "正常 · \(count) 个 Claude 会话在跑" : "没有 Claude 会话在跑"
    }

    func details(at now: Date = Date()) -> String {
        var parts: [String] = []
        if let claude { parts.append("Claude \(claude)") }
        if let loginExpires {
            let days = Int(loginExpires.timeIntervalSince(now) / 86_400)
            parts.append(loginExpires <= now ? "登录已过期" : days < 1 ? "登录今天过期" : "登录 \(days) 天后过期")
        }
        if let diskPercent { parts.append("磁盘 \(diskPercent)%") }
        if let startNote { parts.append(startNote) }
        return parts.joined(separator: " · ")
    }

    /// Something the person should act on soon even though the machine works.
    func warning(at now: Date = Date()) -> String? {
        if let loginExpires, loginExpires.timeIntervalSince(now) < 3 * 86_400 { return "Claude 登录快过期了" }
        if let diskPercent, diskPercent >= 90 { return "磁盘快满了" }
        return nil
    }

    /// The probe prints `key=value` lines. Only the fields named here are
    /// kept: the login report also carries an account, which is dropped.
    static func parse(_ output: String, at now: Date) -> DevMachineHealth {
        var health = DevMachineHealth(checkedAt: now)
        var fields: [String: String] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            guard let equals = line.firstIndex(of: "=") else { continue }
            fields[String(line[..<equals])] = String(line[line.index(after: equals)...])
        }
        guard fields["dewdesk"] == "1" else {
            health.error = "开发机没有按预期回应"
            return health
        }
        health.reachable = true
        if let version = fields["claude"], let first = version.split(separator: " ").first, !first.isEmpty {
            health.claude = String(first.prefix(24))
        }
        if let auth = fields["auth"], let row = try? JSONSerialization.jsonObject(with: Data(auth.utf8)) as? [String: Any] {
            health.loggedIn = row["loggedIn"] as? Bool
            if let expires = row["loginExpiresAt"] as? String {
                let formatter = ISO8601DateFormatter()
                formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                health.loginExpires = formatter.date(from: expires) ?? ISO8601DateFormatter().date(from: expires)
            }
        } else if health.claude != nil { health.loggedIn = false }
        health.sessions = fields["sessions"].flatMap { Int($0) }.map { min(999, max(0, $0)) }
        health.keeper = fields["keeper"] == "1"
        health.hasTmux = fields["keeper"] != "none"
        health.diskPercent = fields["disk"].flatMap { Int($0.replacingOccurrences(of: "%", with: "")) }.map { min(100, max(0, $0)) }
        return health
    }
}

/// Looks at each machine over SSH: is it reachable, is Claude Code installed
/// and logged in, is a session running. The probe only reads. Starting a
/// session happens solely for machines the person switched `keepAlive` on for.
final class DevMachineMonitor {
    static let ssh = "/usr/bin/ssh"
    static let keeperSession = "dewdesk-claude"
    static let probe = """
        export PATH="$HOME/.local/bin:$PATH"
        echo "dewdesk=1"
        if command -v claude >/dev/null 2>&1; then
          echo "claude=$(claude --version 2>/dev/null | head -n 1)"
          echo "auth=$(claude auth status 2>/dev/null | tr -d '\\n' | cut -c1-2000)"
        fi
        n=0
        for f in "$HOME"/.claude/sessions/*.json; do
          [ -e "$f" ] || continue
          p=$(basename "$f" .json)
          case "$p" in ''|*[!0-9]*) continue;; esac
          kill -0 "$p" 2>/dev/null && n=$((n+1))
        done
        echo "sessions=$n"
        if command -v tmux >/dev/null 2>&1; then
          if tmux has-session -t \(keeperSession) 2>/dev/null; then echo "keeper=1"; else echo "keeper=0"; fi
        else
          echo "keeper=none"
        fi
        echo "disk=$(df -P "$HOME" 2>/dev/null | awk 'NR==2 {print $5}')"

        """
    /// One interactive Claude Code session with Remote Control, kept in tmux.
    static let starter = starterScript(session: keeperSession, command: "claude --remote-control")

    /// Starts `command` in a detached tmux session unless that session exists.
    /// Both arguments are constants of this file, never text from outside.
    static func starterScript(session: String, command: String) -> String {
        """
        export PATH="$HOME/.local/bin:$PATH"
        if tmux has-session -t \(session) 2>/dev/null; then echo "started=already"; exit 0; fi
        cd "$HOME" && tmux new-session -d -s \(session) "\(command)" && echo "started=1" || echo "started=0"

        """
    }
    static let checkInterval: TimeInterval = 15 * 60
    static let startInterval: TimeInterval = 30 * 60
    static let maximumMachines = 12

    private(set) var machines: [DevMachine] = []
    private(set) var health: [String: DevMachineHealth] = [:]
    private(set) var isChecking = false
    private(set) var configError: String?
    var onChange: (() -> Void)?

    let configURL: URL
    private let run: CommandRunner
    private let queue = DispatchQueue(label: "virtual-workplace.dev-machines", qos: .utility)
    private var timer: Timer?
    private var lastStart: [String: Date] = [:]
    /// The file as written, including entries that are not usable yet.
    private var saved: [DevMachine] = []

    init(configURL: URL, run: @escaping CommandRunner = { LocalCommand.run($0, $1, input: $2, timeout: $3) }) {
        self.configURL = configURL
        self.run = run
        reload()
    }

    func reload() {
        configError = nil
        guard FileManager.default.fileExists(atPath: configURL.path) else { machines = []; saved = []; return }
        guard let size = (try? configURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= 64 * 1024,
              let data = try? Data(contentsOf: configURL),
              let decoded = try? JSONDecoder().decode([DevMachine].self, from: data) else {
            machines = []; configError = "开发机列表读不懂，请检查 JSON 格式"; return
        }
        saved = decoded
        var seen = Set<String>()
        machines = Array(saved.filter { $0.isValid && seen.insert($0.ssh).inserted }.prefix(Self.maximumMachines))
        if machines.count < saved.count { configError = "有 \(saved.count - machines.count) 台开发机的配置不完整，已跳过" }
        health = health.filter { seen.contains($0.key) }
    }

    /// Checks shortly after launch and then every quarter of an hour.
    func start() {
        guard timer == nil else { return }
        let next = Timer(timeInterval: Self.checkInterval, repeats: true) { [weak self] _ in self?.checkNow() }
        next.tolerance = 60
        RunLoop.main.add(next, forMode: .common)
        timer = next
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in self?.checkNow() }
    }

    func stop() { timer?.invalidate(); timer = nil }

    func checkNow(at now: Date = Date()) {
        reload()
        guard !isChecking, !machines.isEmpty else { onChange?(); return }
        isChecking = true
        onChange?()
        let targets = machines, starts = lastStart
        queue.async { [self] in
            var results: [String: DevMachineHealth] = [:], started: [String: Date] = [:]
            for machine in targets {
                var health = probe(machine, at: now)
                let recently = starts[machine.ssh].map { now.timeIntervalSince($0) < Self.startInterval } ?? false
                if machine.keepAlive == true, health.level == .idle, !health.keeper, !recently {
                    started[machine.ssh] = now
                    if health.hasTmux {
                        let outcome = run(Self.ssh, Self.arguments(for: machine), Data(Self.starter.utf8), 45)
                        health = probe(machine, at: now)
                        health.startNote = outcome.output.contains("started=1") ? "刚拉起了一个会话" : "试过拉起会话，没有成功"
                    } else { health.startNote = "开发机上没有 tmux，没法自动拉起" }
                }
                results[machine.ssh] = health
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.health = results.filter { key, _ in self.machines.contains { $0.ssh == key } }
                self.lastStart.merge(started) { _, new in new }
                self.isChecking = false
                self.onChange?()
            }
        }
    }

    private func probe(_ machine: DevMachine, at now: Date) -> DevMachineHealth {
        let result = run(Self.ssh, Self.arguments(for: machine), Data(Self.probe.utf8), 45)
        guard result.succeeded else {
            var health = DevMachineHealth(checkedAt: now)
            health.error = Self.reason(for: result)
            return health
        }
        return DevMachineHealth.parse(result.output, at: now)
    }

    /// Never interactive: a missing key or ticket fails instead of prompting.
    static func arguments(for machine: DevMachine) -> [String] {
        var arguments = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-o", "ServerAliveInterval=5",
                         "-o", "ServerAliveCountMax=3"]
        if let port = machine.port { arguments += ["-p", String(port)] }
        return arguments + ["--", machine.ssh, "sh", "-s"]
    }

    static func reason(for result: CommandResult) -> String {
        if result.timedOut { return "超时" }
        let text = result.errorOutput.lowercased()
        if ["permission denied", "gssapi", "kerberos", "authentication"].contains(where: text.contains) {
            return "认证失败，在终端运行 kinit 后再试"
        }
        if ["could not resolve", "timed out", "unreachable", "refused", "no route"].contains(where: text.contains) { return "网络不通" }
        let line = result.errorOutput.split(whereSeparator: \.isNewline).last.map(String.init) ?? "ssh 退出码 \(result.status)"
        return String(line.prefix(100))
    }

    func setKeepAlive(_ enabled: Bool, for ssh: String) throws {
        reload()
        guard configError != "开发机列表读不懂，请检查 JSON 格式", machines.contains(where: { $0.ssh == ssh }) else { return }
        for index in saved.indices where saved[index].ssh == ssh { saved[index].keepAlive = enabled ? true : nil }
        if enabled { lastStart.removeValue(forKey: ssh) }
        try save()
        reload()
        onChange?()
    }

    /// Creates an example list the first time, so there is a file to edit.
    func ensureConfigFile() throws {
        guard !FileManager.default.fileExists(atPath: configURL.path) else { return }
        saved = [DevMachine(name: "我的开发机", ssh: "")]
        try save()
        reload()
    }

    private func save() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try FileManager.default.createDirectory(at: configURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(saved).write(to: configURL, options: .atomic)
    }

    /// For menus: nil when every machine is fine.
    var attention: String? {
        let states = machines.compactMap { health[$0.ssh] }
        let down = states.filter { $0.level == .down }.count, idle = states.filter { $0.level == .idle }.count
        if down > 0 { return "\(down) 台有问题" }
        if idle > 0 { return "\(idle) 台没有会话" }
        return nil
    }
}
