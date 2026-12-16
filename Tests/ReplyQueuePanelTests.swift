import AppKit

@main
enum ReplyQueuePanelTests {
    static var checks = 0
    static func expect(_ value: @autoclosure () -> Bool, _ message: String) {
        checks += 1
        if !value() { fatalError("FAIL: \(message)") }
    }
    static func find<T: NSView>(_ identifier: String, in view: NSView, as type: T.Type = T.self) -> T? {
        if view.identifier?.rawValue == identifier, let match = view as? T { return match }
        for child in view.subviews { if let match: T = find(identifier, in: child) { return match } }
        return nil
    }
    static func identifiers(in view: NSView, prefix: String) -> [String] {
        var found: [String] = []
        if let id = view.identifier?.rawValue, id.hasPrefix(prefix) { found.append(id) }
        for child in view.subviews { found += identifiers(in: child, prefix: prefix) }
        return found
    }

    static func main() {
        _ = NSApplication.shared
        let now = Date(timeIntervalSince1970: 1_796_000_000)
        func make(_ suffix: String, _ kind: ReplyItem.Kind, ago: TimeInterval, ask: String? = nil, title: String? = nil) -> ReplyItem {
            ReplyItem(id: "local_\(suffix)", title: title ?? "会话 \(suffix)", kind: kind, ask: ask,
                      since: now.addingTimeInterval(-ago), turn: "turn-\(suffix)")
        }
        let dialog = make("d", .approval, ago: 30)
        let blocked = make("b", .blocked, ago: 7300, ask: "可以按这个提交审批吗？", title: "发布单检查")
        let question = make("q", .question, ago: 90, ask: "要我起草吗？")
        let finished = make("f", .finished, ago: 200_000, ask: "写好了日志")
        let all = ReplyItem.ranked([finished, question, blocked, dialog])

        let panel = ReplyQueuePanelController()
        let root = panel.window!.contentView!
        var opened: [String] = [], dismissed: [String] = [], restored = 0
        panel.onOpen = { opened.append($0.id) }
        panel.onDismiss = { dismissed.append($0.id) }
        panel.onRestore = { restored += 1 }
        expect(panel.window?.isVisible == false, "building the panel does not show it")

        panel.update(items: all, unavailable: nil, hidden: 0, now: now)
        root.layoutSubtreeIfNeeded()
        let summary: NSTextField = find("reply-summary", in: root)!
        expect(summary.stringValue == "3 个会话等你回复 · 1 个做完待查看", "the heading counts both groups")
        expect(identifiers(in: root, prefix: "reply-row:") == ["reply-row:local_d", "reply-row:local_b", "reply-row:local_q", "reply-row:local_f"],
               "rows follow the ranked order")
        expect((find("reply-heading-reply", in: root) as NSTextField?)?.stringValue == "等你回复 · 3"
               && (find("reply-heading-finished", in: root) as NSTextField?)?.stringValue == "做完了，之后你还没打开过 · 1",
               "the two groups are labelled")
        expect((find("reply-kind:local_b", in: root) as NSTextField?)?.stringValue == "卡住等你"
               && (find("reply-title:local_b", in: root) as NSTextField?)?.stringValue == "发布单检查"
               && (find("reply-ask:local_b", in: root) as NSTextField?)?.stringValue == "可以按这个提交审批吗？"
               && (find("reply-waited:local_b", in: root) as NSTextField?)?.stringValue == "2 小时前",
               "a row shows what kind of wait it is, the title, the question and how long ago")
        expect((find("reply-ask:local_d", in: root) as NSTextField?)?.stringValue == "有一个确认或提问对话框开着",
               "an open dialog explains itself without any conversation text")
        let restore: NSButton = find("reply-restore", in: root)!
        expect(restore.isHidden, "nothing ignored, nothing to restore")

        (find("reply-open:local_b", in: root) as NSButton?)?.performClick(nil)
        (find("reply-dismiss:local_q", in: root) as NSButton?)?.performClick(nil)
        expect(opened == ["local_b"] && dismissed == ["local_q"], "each row's buttons act on that conversation only")

        // The heartbeat refreshes waiting times without rebuilding rows.
        let row = find("reply-row:local_b", in: root) as NSView?
        panel.update(items: all, unavailable: nil, hidden: 0, now: now.addingTimeInterval(3600))
        expect(find("reply-row:local_b", in: root) as NSView? === row, "an unchanged list keeps its rows")
        expect((find("reply-waited:local_b", in: root) as NSTextField?)?.stringValue == "3 小时前", "waiting time keeps counting")

        panel.update(items: all.filter { $0.id != "local_q" }, unavailable: nil, hidden: 1, now: now)
        expect(find("reply-row:local_q", in: root) as NSView? == nil && !restore.isHidden && restore.title == "恢复已忽略（1）",
               "an ignored row leaves and can be brought back")
        restore.performClick(nil)
        expect(restored == 1, "restore asks the owner to bring everything back")

        // Questions left unanswered for days move to the bottom and stop counting.
        let stale = make("s", .blocked, ago: 5 * 86_400, ask: "很久以前的问题？"), staleDialog = make("sd", .approval, ago: 9 * 86_400)
        let aged = ReplyItem.ranked(all + [stale, staleDialog])
        panel.update(items: aged, unavailable: nil, hidden: 0, now: now)
        expect(summary.stringValue == "4 个会话等你回复 · 1 个做完待查看 · 1 个更早停下的", "the heading separates what is current from what has waited for days")
        expect(identifiers(in: root, prefix: "reply-row:") == ["reply-row:local_d", "reply-row:local_sd", "reply-row:local_b", "reply-row:local_q",
                                                             "reply-row:local_f", "reply-row:local_s"],
               "an open dialog is always current; an old question goes below everything else")
        expect((find("reply-heading-earlier", in: root) as NSTextField?)?.stringValue == "三天前就停下、一直没回的 · 1", "the last group is labelled")
        let keptRow = find("reply-row:local_b", in: root) as NSView?
        panel.update(items: aged, unavailable: nil, hidden: 0, now: now.addingTimeInterval(3 * 86_400))
        expect(summary.stringValue == "2 个会话等你回复 · 1 个做完待查看 · 3 个更早停下的" && find("reply-row:local_b", in: root) as NSView? !== keptRow
               && identifiers(in: root, prefix: "reply-row:").suffix(3) == ["reply-row:local_b", "reply-row:local_s", "reply-row:local_q"],
               "items age out of the current group on their own")
        expect(ReplyQueueMenus.waiting(in: aged, at: now) == 4 && ReplyQueueMenus.title(for: aged, at: now) == "待回复（4）"
               && ReplyQueueMenus.title(for: [stale, finished], at: now) == "待回复", "the badge counts current conversations only")

        panel.update(items: [finished], unavailable: nil, hidden: 0, now: now)
        expect(summary.stringValue == "1 个做完待查看" && find("reply-heading-reply", in: root) as NSTextField? == nil,
               "an empty group has no heading")
        panel.update(items: [], unavailable: nil, hidden: 0, now: now)
        expect(summary.stringValue == "没有等你回复的会话" && identifiers(in: root, prefix: "reply-row:").isEmpty, "an empty list says so")
        panel.update(items: [], unavailable: "没有找到 Claude 桌面版的会话记录", hidden: 0, now: now)
        expect(summary.stringValue == "没有找到 Claude 桌面版的会话记录", "a missing source is explained instead of looking empty")
        let unsafe = ReplyItem(id: "not a session", title: "坏的", kind: .blocked, since: now, turn: "t")
        panel.update(items: [unsafe], unavailable: nil, hidden: 0, now: now)
        expect((find("reply-open:not a session", in: root) as NSButton?)?.isEnabled == false, "a row without a valid link cannot be opened")

        // The same list as a menu.
        let menus = ReplyQueueMenus()
        var current = all, reason: String?
        var menuOpened: [String] = [], shown = 0
        menus.items = { current }
        menus.unavailable = { reason }
        menus.onOpen = { menuOpened.append($0.id) }
        menus.onShowPanel = { shown += 1 }
        let item = menus.makeItem()
        let menu = item.submenu!
        menus.refreshTitles(at: now)
        expect(item.title == "待回复（3）", "the menu title counts conversations waiting for a reply, not finished ones")
        menus.populate(menu, now: now)
        let titles = menu.items.map { $0.isSeparatorItem ? "—" : $0.title }
        expect(titles == ["等你回复", "等你确认 · 会话 d · 刚刚", "卡住等你 · 发布单检查 · 2 小时前", "问了下一步 · 会话 q · 1 分钟前",
                          "—", "做完待查看", "会话 f · 2 天前", "—", "打开待回复清单…"], "the menu lists both groups in order: \(titles)")
        expect(menu.items[0].isEnabled == false && menu.items[2].toolTip == "可以按这个提交审批吗？", "headings are inert; rows carry the question")
        menu.performActionForItem(at: 2)
        menu.performActionForItem(at: menu.items.count - 1)
        expect(menuOpened == ["local_b"] && shown == 1, "choosing a row opens that conversation; the last item opens the panel")
        current = (0..<20).map { make("n\($0)", .blocked, ago: TimeInterval($0 * 100)) }
        menus.populate(menu, now: now)
        expect(menu.items.filter { $0.representedObject != nil }.count == ReplyQueueMenus.maximumRows
               && menu.items.contains { $0.title == "还有 8 个，见清单" }, "a long list is capped and says how many more")
        current = aged; menus.populate(menu, now: now)
        expect(menu.items.contains { $0.title == "另有 1 个三天前就停下的，见清单" } && !menu.items.contains { $0.title.contains("会话 s ·") },
               "old questions are one line in the menu, not rows")
        current = [stale]; menus.populate(menu, now: now)
        expect(menu.items.map(\.title).prefix(2) == ["近三天没有新的等你回复", "另有 1 个三天前就停下的，见清单"], "a menu with only old questions says so")
        current = [finished]; menus.refreshTitles(at: now)
        expect(item.title == "待回复", "no badge when nothing needs a reply")
        current = []; menus.populate(menu, now: now)
        expect(menu.items.first?.title == "没有等你回复的会话", "an empty menu says so")
        reason = "切到「Claude 实时任务」后，这里列出等你回复的会话"; menus.populate(menu, now: now)
        expect(menu.items.first?.title == reason && menu.items.last?.title == "打开待回复清单…", "an unavailable list explains why")

        print("PASS: \(checks) reply queue panel checks")
    }
}
