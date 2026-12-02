import Darwin
import Foundation

// dewdesk-bridge: run by Claude Code / Codex hooks. Forwards the hook's JSON
// to Dewdesk's island socket; for a permission request it waits for the
// user's answer and prints it in the form the agent reads.
//
// It must never get in the agent's way: when Dewdesk is not running, the
// socket is not ours, or anything fails, it exits 0 and prints nothing, and
// the agent carries on with its own prompt.

@main
enum DewdeskBridge {
    static func main() {
        let arguments = CommandLine.arguments
        let environment = ProcessInfo.processInfo.environment
        if environment["DEWDESK_ISLAND_SKIP"] == "1" { exit(0) }
        let source = value(after: "--source", in: arguments) ?? "claude"
        let socketPath = value(after: "--socket", in: arguments)
            ?? environment["DEWDESK_ISLAND_SOCKET"]
            ?? NSHomeDirectory() + "/Library/Application Support/VirtualWorkplace/Island/island.sock"

        // Not running (or not ours): stay out of the way.
        var info = stat()
        guard lstat(socketPath, &info) == 0, (info.st_mode & S_IFMT) == S_IFSOCK, info.st_uid == getuid() else { exit(0) }

        alarm(5)
        let input = FileHandle.standardInput.readDataToEndOfFile()
        alarm(0)
        guard input.count <= 32 * 1024 * 1024,
              var payload = (try? JSONSerialization.jsonObject(with: input)) as? [String: Any],
              payload["session_id"] is String, let event = payload["hook_event_name"] as? String else { exit(0) }

        // Tool output can be large and the island never shows it.
        payload["tool_response"] = nil
        payload["_source"] = source
        let agent = agentProcess(source: source)
        payload["_agent_pid"] = Int(agent.pid)
        if let tty = agent.tty { payload["_tty"] = tty }
        if let bundle = environment["__CFBundleIdentifier"], !bundle.isEmpty { payload["_term_bundle"] = bundle }
        if let program = environment["TERM_PROGRAM"], !program.isEmpty { payload["_term_program"] = program }
        if let iterm = environment["ITERM_SESSION_ID"], let guid = iterm.split(separator: ":").last { payload["_iterm_session"] = String(guid) }
        if environment["TMUX"] != nil, let pane = environment["TMUX_PANE"] { payload["_tmux_pane"] = pane }

        let waits = event == "PermissionRequest"
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { exit(0) }
        alarm(waits ? 8 : 4)
        guard let fd = connect(to: socketPath) else { exit(0) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        guard sendAll(fd, body) else { exit(0) }
        shutdown(fd, SHUT_WR)
        if waits {
            // The user may take minutes or hours; the agent's own timeout governs.
            alarm(0)
        } else {
            var timeout = timeval(tv_sec: 2, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        }
        let answer = receiveAll(fd)
        close(fd)
        if waits, !answer.isEmpty, (try? JSONSerialization.jsonObject(with: answer)) is [String: Any] {
            FileHandle.standardOutput.write(answer)
        }
        exit(0)
    }

    static func value(after flag: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }

    static func connect(to path: String) -> Int32? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { close(fd); return nil }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: bytes)
            buffer[bytes.count] = 0
        }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else { close(fd); return nil }
        // The listener must be this user's too.
        var uid = uid_t(), gid = gid_t()
        guard getpeereid(fd, &uid, &gid) == 0, uid == getuid() else { close(fd); return nil }
        return fd
    }

    static func sendAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if written < 0 { if errno == EINTR { continue }; return false }
                offset += written
            }
            return true
        }
    }

    static func receiveAll(_ fd: Int32) -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while data.count < 16 * 1024 * 1024 {
            let count = read(fd, &buffer, buffer.count)
            if count < 0 { if errno == EINTR { continue }; break }
            if count == 0 { break }
            data.append(contentsOf: buffer[..<count])
        }
        return data
    }

    struct Process { var pid: pid_t; var tty: String? }

    /// The agent process the hook belongs to: hooks often run through `sh -c`,
    /// so walk up from the parent to the first `claude` / `codex`.
    static func agentProcess(source: String) -> Process {
        let parent = getppid()
        var pid = parent
        let names: Set<String> = source == "codex" ? ["codex", "codex-cli"] : ["claude", "claude.exe"]
        for _ in 0..<10 {
            guard pid > 1, let info = kinfo(pid) else { break }
            if names.contains(info.name.lowercased()) || info.name.lowercased().hasPrefix(source) {
                return Process(pid: pid, tty: info.tty)
            }
            pid = info.parent
        }
        return Process(pid: parent, tty: kinfo(parent)?.tty)
    }

    static func kinfo(_ pid: pid_t) -> (name: String, parent: pid_t, tty: String?)? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let name = withUnsafePointer(to: &info.kp_proc.p_comm) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXCOMLEN) + 1) { String(cString: $0) }
        }
        var tty: String?
        let device = info.kp_eproc.e_tdev
        if device != -1, let raw = devname(device, S_IFCHR) {
            let value = String(cString: raw)
            if value != "??" { tty = "/dev/" + value }
        }
        return (name, info.kp_eproc.e_ppid, tty)
    }
}
