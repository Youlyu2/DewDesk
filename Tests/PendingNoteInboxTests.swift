import Foundation

@main
enum PendingNoteInboxTests {
    static var checks = 0
    static func expect(_ value: @autoclosure () -> Bool, _ message: String) {
        checks += 1
        if !value() { fatalError("FAIL: \(message)") }
    }
    static func rejects(_ message: String, _ action: () throws -> Void) {
        do { try action(); fatalError("FAIL: expected rejection: \(message)") }
        catch { checks += 1 }
    }
    static func main() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("workplace-inbox-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("notes.json")
        let store = PendingNoteStore(url: url)
        let inbox = PendingNoteInbox(store: store)
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        expect(inbox.notes.isEmpty && !inbox.canUndo, "fresh inbox is empty")
        try inbox.add("  修复登录\n保留换行与完整需求  ", at: date)
        let original = inbox.notes[0]
        expect(original.text == "修复登录\n保留换行与完整需求", "save trims only surrounding whitespace")
        expect(original.slot == 0 && original.createdAt == date, "new note keeps stable location and original time")
        let reopened = PendingNoteInbox(store: store)
        expect(reopened.notes == inbox.notes, "restart restores pending note without resetting wait")
        try inbox.add("第二条", at: date.addingTimeInterval(1))
        let second = inbox.notes[1]
        try inbox.remove(id: original.id)
        expect(inbox.notes == [second] && second.slot == 1, "removal leaves another visitor in its own slot")
        expect(inbox.canUndo, "marking handed off can be undone")
        try inbox.add("第三条", at: date.addingTimeInterval(2))
        expect(inbox.notes.last?.slot == 0, "new arrival can use a vacant slot")
        try inbox.undoRemoval()
        let returned = inbox.notes.first { $0.id == original.id }!
        expect(returned.createdAt == original.createdAt && returned.text == original.text, "undo restores identity and wait")
        expect(returned.slot == 2 && Set(inbox.notes.compactMap(\.slot)).count == 3, "undo uses a new vacant slot if needed")
        expect(!inbox.canUndo, "undo is consumed once")
        let before = inbox.notes
        rejects("blank notes") { try inbox.add(" \n ") }
        expect(inbox.notes == before && (try? store.read()) == before, "invalid input never changes memory or disk")
        for i in 3..<12 { try inbox.add("访客 \(i)", at: date.addingTimeInterval(Double(i))) }
        expect(inbox.notes.count == 12 && Set(inbox.notes.compactMap(\.slot)) == Set(0..<12),
               "there is no capacity: visitors past eight take seats 8, 9, … and join the crowd")
        let originalSeat = inbox.notes.first { $0.id == original.id }!.slot
        try inbox.remove(id: original.id)
        try inbox.add("补充访客")
        expect(inbox.notes.last?.slot == originalSeat, "a new arrival reuses the lowest vacant seat")
        expect(inbox.canUndo, "undo stays available however crowded the yard is")
        try inbox.undoRemoval()
        expect(inbox.notes.first { $0.id == original.id }?.slot == 12, "undo moves a returning visitor to the next free seat")
        try inbox.remove(id: second.id)
        let writableBefore = inbox.notes
        // A directory at the destination makes atomic replacement fail even as
        // a privileged user; avoid relying on chmod-based permission tests.
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        rejects("write failure") { try inbox.add("不要丢掉这个草稿") }
        expect(inbox.notes == writableBefore, "failed disk save never publishes a phantom arrival")
        rejects("remove failure") { try inbox.remove(id: writableBefore[0].id) }
        expect(inbox.notes == writableBefore, "failed removal keeps the visitor")
        try FileManager.default.removeItem(at: url)
        let corrupt = Data("{broken note file".utf8)
        try corrupt.write(to: url)
        let damaged = PendingNoteInbox(store: store, fallback: [original])
        expect(damaged.loadError != nil && damaged.notes == [original], "corrupt inbox shows valid last snapshot read-only")
        rejects("cannot overwrite damaged inbox") { try damaged.add("new") }
        expect((try? Data(contentsOf: url)) == corrupt, "damaged original file is preserved")

        // External writers (e.g. a Lark watcher) must show up live and must not
        // be clobbered by the app's next in-memory mutation.
        let liveURL = folder.appendingPathComponent("live.json")
        let liveStore = PendingNoteStore(url: liveURL)
        let live = PendingNoteInbox(store: liveStore)
        try live.add("应用内便签", at: date)
        expect(!live.reloadIfChanged(), "own write is not reported as external change")
        let external = PendingNote(id: "lark-om_test", text: "【飞书】看下 MR", createdAt: date.addingTimeInterval(5), slot: 3)
        try liveStore.write(live.notes + [external])
        expect(live.reloadIfChanged() && live.notes.contains(external), "external addition appears on reload")
        expect(!live.reloadIfChanged(), "unchanged file is not reloaded twice")
        let appNote = live.notes[0]
        try liveStore.write([appNote, external, PendingNote(id: "lark-om_two", text: "第二条外部", createdAt: date, slot: 4)])
        try live.remove(id: appNote.id)
        expect(live.notes.map(\.id) == ["lark-om_test", "lark-om_two"] && (try? liveStore.read()) == live.notes,
               "app mutation merges onto an unseen external write")
        try liveStore.write([PendingNote(id: "lark-om_test", text: "【飞书】看下 MR", createdAt: date, slot: 3, priority: nil, heat: 6),
                             PendingNote(id: "lark-om_two", text: "第二条外部", createdAt: date, slot: 4)])
        try live.setPriority(id: "lark-om_two", to: PendingNote.highPriority)
        expect(live.notes.map(\.priority) == [nil, 2] && live.notes[0].heat == 6 && live.notes[1].slot == 4
               && (try? liveStore.read()) == live.notes,
               "raising a priority is saved, merges onto external heat and keeps the seat")
        try live.setPriority(id: "lark-om_two", to: PendingNote.normalPriority)
        try live.setPriority(id: "missing", to: PendingNote.highPriority)
        expect(live.notes[1].priority == nil && (try? liveStore.read()) == live.notes,
               "back to normal clears the field; unknown ids are ignored")
        try Data("{oops".utf8).write(to: liveURL, options: .atomic)
        let lastGood = live.notes
        expect(!live.reloadIfChanged() && live.loadError != nil && live.notes == lastGood, "damaged external write keeps last good list")
        rejects("no overwrite of damaged external file") { try live.add("x") }
        rejects("no priority change on a damaged file") { try live.setPriority(id: "lark-om_two", to: 2) }
        try liveStore.write(lastGood)
        live.reloadIfChanged()
        expect(live.loadError == nil, "repaired file clears the error")

        // A retired session marker (the old 自主工作 "autopilot") is dropped on read, not fatal.
        let oldURL = folder.appendingPathComponent("old.json")
        try Data(#"[{"id":"a","text":"旧任务","createdAt":0,"session":"autopilot"},{"id":"b","text":"开了会话","createdAt":0,"session":"local_00000000-0000-4000-8000-000000000001"}]"#.utf8).write(to: oldURL)
        let old = PendingNoteInbox(store: PendingNoteStore(url: oldURL))
        expect(old.loadError == nil && old.notes.map(\.text) == ["旧任务", "开了会话"] && old.notes[0].session == nil
               && old.notes[1].session == "local_00000000-0000-4000-8000-000000000001",
               "an unknown session marker is dropped instead of refusing the inbox")
        print("PASS: \(checks) pending inbox checks")
    }
}
