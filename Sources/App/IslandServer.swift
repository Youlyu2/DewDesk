import Darwin
import Foundation

/// The island's Unix socket. Each hook run of `dewdesk-bridge` connects once,
/// writes one JSON event, half-closes, and reads the answer until EOF. The
/// socket accepts only this user's processes.
final class IslandServer {
    static let maximumEventBytes = 8 * 1024 * 1024
    let path: String
    /// Called on the main queue with each event and the connection to answer.
    var onEvent: ((Data, IslandConnection) -> Void)?
    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private let queue = DispatchQueue(label: "dewdesk.island.accept")

    init(path: String) { self.path = path }

    static func defaultPath(stateDirectory: URL) -> String {
        stateDirectory.appendingPathComponent("Island/island.sock").path
    }

    var isRunning: Bool { listenFD >= 0 }

    func start() throws {
        guard listenFD < 0 else { return }
        let directory = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { throw failure("socket path too long") }
        // Only replace a stale socket of ours, never another kind of file.
        var info = stat()
        if lstat(path, &info) == 0 {
            guard (info.st_mode & S_IFMT) == S_IFSOCK, info.st_uid == getuid() else { throw failure("\(path) is not our socket") }
            unlink(path)
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw failure("socket() failed") }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: bytes)
            buffer[bytes.count] = 0
        }
        let size = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, size) }
        }
        guard bound == 0, chmod(path, 0o600) == 0, listen(fd, 64) == 0 else {
            close(fd)
            throw failure("bind/listen failed: \(String(cString: strerror(errno)))")
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        listenFD = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptPending() }
        source.setCancelHandler { close(fd) }
        source.resume()
        acceptSource = source
    }

    func stop() {
        acceptSource?.cancel()
        acceptSource = nil
        if listenFD >= 0 { unlink(path) }
        listenFD = -1
    }

    private func acceptPending() {
        while true {
            let client = accept(listenFD, nil, nil)
            guard client >= 0 else { return }
            var uid = uid_t(), gid = gid_t()
            guard getpeereid(client, &uid, &gid) == 0, uid == getuid() else { close(client); continue }
            var on: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) & ~O_NONBLOCK)
            var timeout = timeval(tv_sec: 3, tv_usec: 0)
            setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            let connection = IslandConnection(fd: client)
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let data = connection.readRequest(limit: Self.maximumEventBytes) else { connection.reply(nil); return }
                DispatchQueue.main.async {
                    guard let self, let handler = self.onEvent else { connection.reply(nil); return }
                    handler(data, connection)
                }
            }
        }
    }

    private func failure(_ message: String) -> NSError {
        NSError(domain: "DewdeskIsland", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

/// One bridge connection. `reply` writes the answer (if any) and closes it;
/// later calls do nothing.
final class IslandConnection {
    private let fd: Int32
    private let lock = NSLock()
    private var closed = false
    /// The bridge's process id: when it is gone, the agent answered by itself.
    let peerPID: pid_t?

    init(fd: Int32) {
        self.fd = fd
        var pid = pid_t()
        var size = socklen_t(MemoryLayout<pid_t>.size)
        // SOL_LOCAL = 0, LOCAL_PEERPID = 2 (sys/un.h).
        peerPID = getsockopt(fd, 0, 2, &pid, &size) == 0 && pid > 0 ? pid : nil
    }

    deinit { reply(nil) }

    fileprivate func readRequest(limit: Int) -> Data? {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let count = read(fd, &buffer, buffer.count)
            if count < 0 { if errno == EINTR { continue }; return nil }
            if count == 0 { break }
            data.append(contentsOf: buffer[..<count])
            if data.count > limit { return nil }
        }
        return data.isEmpty ? nil : data
    }

    var isClosed: Bool { lock.lock(); defer { lock.unlock() }; return closed }

    /// Whether the bridge process is still waiting on this connection.
    var peerIsAlive: Bool {
        guard let peerPID else { return true }
        return kill(peerPID, 0) == 0 || errno == EPERM
    }

    func reply(_ data: Data?) {
        lock.lock()
        guard !closed else { lock.unlock(); return }
        closed = true
        lock.unlock()
        if let data, !data.isEmpty {
            data.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    let written = write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                    if written < 0 { if errno == EINTR { continue }; break }
                    offset += written
                }
            }
        }
        close(fd)
    }
}
