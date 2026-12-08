import Darwin
import Foundation

/// Where DewDesk keeps its data, and the move from the folder it used while it
/// was called Virtual Workplace.
enum AppPaths {
    static let folderName = "DewDesk"
    static let legacyFolderName = "VirtualWorkplace"

    /// The real user home: NSHomeDirectory may point inside legacyScreenSaver's sandbox container.
    static var home: String {
        if let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir { return String(cString: directory) }
        return NSHomeDirectory()
    }

    static func supportDirectory(home: String = AppPaths.home) -> URL {
        URL(fileURLWithPath: home).appendingPathComponent("Library/Application Support/\(folderName)", isDirectory: true)
    }

    static func legacySupportDirectory(home: String = AppPaths.home) -> URL {
        URL(fileURLWithPath: home).appendingPathComponent("Library/Application Support/\(legacyFolderName)", isDirectory: true)
    }

    enum Migration: Equatable {
        case nothingToDo
        /// The whole legacy folder was renamed and a link left in its place.
        case moved
        /// Both folders existed: these items stayed behind because the new folder already had them.
        case merged(leftBehind: [String])
    }

    /// Moves the legacy folder to the new name and leaves a symbolic link at
    /// the old path, so anything still using it (the Lark watcher's launch
    /// agent, an older screen saver, hooks installed before the rename) keeps
    /// working. Nothing is overwritten: when both folders exist, only items
    /// the new folder lacks are moved.
    @discardableResult
    static func migrateLegacyFolder(home: String = AppPaths.home, fileManager: FileManager = .default) throws -> Migration {
        let old = legacySupportDirectory(home: home), new = supportDirectory(home: home)
        var info = stat()
        guard lstat(old.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
            // Already a link (or never existed): make sure the link exists once the new folder does.
            if lstat(old.path, &info) != 0, fileManager.fileExists(atPath: new.path) {
                try? fileManager.createSymbolicLink(at: old, withDestinationURL: new)
            }
            return .nothingToDo
        }
        if !fileManager.fileExists(atPath: new.path) {
            try fileManager.createDirectory(at: new.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fileManager.moveItem(at: old, to: new)
            try fileManager.createSymbolicLink(at: old, withDestinationURL: new)
            return .moved
        }
        var leftBehind: [String] = []
        for name in try fileManager.contentsOfDirectory(atPath: old.path) {
            let target = new.appendingPathComponent(name)
            if fileManager.fileExists(atPath: target.path) || (try? fileManager.destinationOfSymbolicLink(atPath: target.path)) != nil {
                leftBehind.append(name)
            } else {
                try fileManager.moveItem(at: old.appendingPathComponent(name), to: target)
            }
        }
        if leftBehind.isEmpty {
            try fileManager.removeItem(at: old)
            try fileManager.createSymbolicLink(at: old, withDestinationURL: new)
        }
        return .merged(leftBehind: leftBehind.sorted())
    }
}
