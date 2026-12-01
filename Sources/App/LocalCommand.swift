import Foundation
import Darwin

struct CommandResult: Equatable {
    var status: Int32
    var output: String
    var errorOutput: String = ""
    var timedOut = false
    var succeeded: Bool { status == 0 && !timedOut }
}

/// (executable, arguments, standard input, timeout). Tests substitute a fake.
typealias CommandRunner = (_ executable: String, _ arguments: [String], _ input: Data?, _ timeout: TimeInterval) -> CommandResult

/// Runs a local command to completion with a hard time limit and bounded
/// output. It never asks for a password: git is told not to prompt, there is
/// no terminal, and standard input is empty unless the caller supplies it.
/// Blocking — call it from a background queue only.
enum LocalCommand {
    private static let maximumOutput = 1 << 20
    private static let ignoreBrokenPipes: Void = { signal(SIGPIPE, SIG_IGN) }()

    private final class Collector {
        private let lock = NSLock()
        private var data = Data()
        func append(_ chunk: Data) {
            lock.lock(); defer { lock.unlock() }
            if data.count < LocalCommand.maximumOutput { data.append(chunk.prefix(LocalCommand.maximumOutput - data.count)) }
        }
        var text: String {
            lock.lock(); defer { lock.unlock() }
            return String(decoding: data, as: UTF8.self)
        }
    }

    static func run(_ executable: String, _ arguments: [String], input: Data? = nil, timeout: TimeInterval) -> CommandResult {
        _ = ignoreBrokenPipes
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_TERMINAL_PROMPT"] = "0"
        // Reading a status must not take the index lock away from whoever is working there.
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        environment["LC_MESSAGES"] = "C"
        process.environment = environment
        let out = Pipe(), err = Pipe(), stdin = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = input == nil ? FileHandle.nullDevice : stdin
        let collected = Collector(), errors = Collector()
        // An empty read is the end of the stream. Waiting for it is bounded
        // below, because a child that outlives the command can keep a pipe open.
        let outEnded = DispatchSemaphore(value: 0), errEnded = DispatchSemaphore(value: 0)
        out.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty { handle.readabilityHandler = nil; outEnded.signal() } else { collected.append(chunk) }
        }
        err.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty { handle.readabilityHandler = nil; errEnded.signal() } else { errors.append(chunk) }
        }
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do { try process.run() } catch {
            out.fileHandleForReading.readabilityHandler = nil
            err.fileHandleForReading.readabilityHandler = nil
            return CommandResult(status: -1, output: "", errorOutput: error.localizedDescription)
        }
        if let input {
            try? stdin.fileHandleForWriting.write(contentsOf: input)
            try? stdin.fileHandleForWriting.close()
        }
        var timedOut = false
        if finished.wait(timeout: .now() + timeout) == .timedOut {
            timedOut = true
            process.terminate()
            if finished.wait(timeout: .now() + 2) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                finished.wait()
            }
        }
        if !timedOut {
            _ = outEnded.wait(timeout: .now() + 1)
            _ = errEnded.wait(timeout: .now() + 1)
        }
        out.fileHandleForReading.readabilityHandler = nil
        err.fileHandleForReading.readabilityHandler = nil
        return CommandResult(status: process.terminationStatus, output: collected.text,
                             errorOutput: errors.text, timedOut: timedOut)
    }
}
