import Foundation

/// The move from …/Application Support/VirtualWorkplace to …/DewDesk.
@main
enum AppPathsTests {
    static var checks = 0
    static func expect(_ value: @autoclosure () -> Bool, _ message: String) {
        checks += 1
        if !value() { fatalError("FAIL: \(message)") }
    }

    static func main() {
        let fm = FileManager.default
        func fresh() -> String {
            let home = fm.temporaryDirectory.appendingPathComponent("dewdesk-paths-\(UUID().uuidString)").path
            try! fm.createDirectory(atPath: home + "/Library/Application Support", withIntermediateDirectories: true)
            return home
        }
        func write(_ path: String, _ text: String) {
            try! fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try! text.write(toFile: path, atomically: true, encoding: .utf8)
        }
        func read(_ path: String) -> String? { try? String(contentsOfFile: path, encoding: .utf8) }

        // Only the old folder: it is renamed and a link left behind.
        var home = fresh()
        var old = AppPaths.legacySupportDirectory(home: home).path, new = AppPaths.supportDirectory(home: home).path
        write(old + "/state.json", "state"); write(old + "/LarkTodo/status.json", "lark")
        expect(try! AppPaths.migrateLegacyFolder(home: home) == .moved, "moved")
        expect(read(new + "/state.json") == "state" && read(new + "/LarkTodo/status.json") == "lark", "data in the new folder")
        expect((try? fm.destinationOfSymbolicLink(atPath: old)) == new, "link at the old path")
        expect(read(old + "/state.json") == "state", "old path still reads through the link")
        expect(try! AppPaths.migrateLegacyFolder(home: home) == .nothingToDo, "second run does nothing")
        try? fm.removeItem(atPath: home)

        // Both folders: move what the new one lacks, never overwrite.
        home = fresh()
        old = AppPaths.legacySupportDirectory(home: home).path; new = AppPaths.supportDirectory(home: home).path
        write(old + "/state.json", "old state"); write(old + "/Backups/a", "old backup")
        write(new + "/Backups/b", "new backup")
        expect(try! AppPaths.migrateLegacyFolder(home: home) == .merged(leftBehind: ["Backups"]), "merge leaves conflicts")
        expect(read(new + "/state.json") == "old state", "missing item moved")
        expect(read(new + "/Backups/b") == "new backup" && read(old + "/Backups/a") == "old backup", "conflict untouched")
        expect((try? fm.destinationOfSymbolicLink(atPath: old)) == nil, "no link while the old folder still holds things")
        try? fm.removeItem(atPath: home)

        // Both folders without conflicts: old one replaced by a link.
        home = fresh()
        old = AppPaths.legacySupportDirectory(home: home).path; new = AppPaths.supportDirectory(home: home).path
        write(old + "/state.json", "s"); write(new + "/Backups/b", "b")
        expect(try! AppPaths.migrateLegacyFolder(home: home) == .merged(leftBehind: []), "clean merge")
        expect((try? fm.destinationOfSymbolicLink(atPath: old)) == new, "link after a clean merge")
        try? fm.removeItem(atPath: home)

        // Nothing old: nothing happens; a new folder alone gets the compatibility link.
        home = fresh()
        expect(try! AppPaths.migrateLegacyFolder(home: home) == .nothingToDo, "nothing to move")
        expect(!fm.fileExists(atPath: AppPaths.legacySupportDirectory(home: home).path), "no link without a new folder")
        write(AppPaths.supportDirectory(home: home).path + "/state.json", "s")
        _ = try! AppPaths.migrateLegacyFolder(home: home)
        expect(read(AppPaths.legacySupportDirectory(home: home).path + "/state.json") == "s", "link added for old readers")
        try? fm.removeItem(atPath: home)
        print("AppPathsTests passed \(checks) checks")
    }
}
