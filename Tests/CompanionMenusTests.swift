import AppKit
import IOKit.pwr_mgt

@main
enum CompanionMenusTests {
    static var checks = 0
    static func expect(_ value: @autoclosure () -> Bool, _ message: String) {
        checks += 1
        if !value() { fatalError("FAIL: \(message)") }
    }
    static func write(_ object: [String: Any], to url: URL) throws {
        try JSONSerialization.data(withJSONObject: object).write(to: url, options: .atomic)
    }
    /// Names of idle-sleep assertions this process currently holds, as macOS reports them.
    static func ownAssertions() -> [String] {
        var raw: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&raw) == kIOReturnSuccess,
              let all = raw?.takeRetainedValue() as? [NSNumber: [[String: Any]]] else { return [] }
        let own = NSNumber(value: ProcessInfo.processInfo.processIdentifier)
        return (all[own] ?? []).filter { ($0["AssertType"] as? String) == "PreventUserIdleSystemSleep" }
            .compactMap { $0["AssertName"] as? String }
    }

    static func main() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("companion-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let directory = folder.appendingPathComponent("LarkTodo")
        let control = LarkTodoControl(directory: directory)
        expect(control.status() == nil, "no status file means the service was never installed")

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let models: [[String: Any]] = [["id": "model-a", "name": "A"], ["id": "model-b", "name": "B"], ["id": "", "name": "bad"]]
        let now = Date()
        try write(["heartbeat": now.timeIntervalSince1970, "enabled": true, "model": "model-a", "models": models,
                   "last_poll": "2026-11-30T17:41:48-08:00",
                   "last_judge": ["summary": "无新待办"]], to: directory.appendingPathComponent("status.json"))
        var status = control.status(now: now)!
        expect(status.alive && status.enabled && status.model == "model-a", "a fresh heartbeat reads as running")
        expect(status.models == [.init(id: "model-a", name: "A"), .init(id: "model-b", name: "B")],
               "the model list comes from the service; malformed entries are dropped")
        expect(status.lastPoll == "17:41" && status.lastJudgeSummary == "无新待办", "last check and summary are shown compactly")
        expect(control.status(now: now.addingTimeInterval(21 * 60))!.alive == false, "a stale heartbeat reads as not running")

        try control.setEnabled(false)
        status = control.status(now: now)!
        expect(!status.enabled && status.model == "model-a", "pausing is visible immediately, before the service reacts")
        try control.setModel("model-b")
        let config = try JSONSerialization.jsonObject(with: Data(contentsOf: directory.appendingPathComponent("config.json"))) as! [String: Any]
        expect(config["enabled"] as? Bool == false && config["model"] as? String == "model-b",
               "choosing a model keeps the on/off choice in the same config file")
        expect(control.status(now: now)!.model == "model-b", "the chosen model is shown")
        try write(["enabled": true, "model": "not-offered"], to: directory.appendingPathComponent("config.json"))
        status = control.status(now: now)!
        expect(status.enabled && status.model == "model-a", "a model the service does not offer is never shown as selected")
        try Data("{broken".utf8).write(to: directory.appendingPathComponent("config.json"))
        expect(control.status(now: now)!.enabled, "a damaged config falls back to the service's own status")
        try control.setEnabled(false)
        expect(control.status(now: now)!.enabled == false, "a damaged config is replaced by the next choice")

        let keepAwake = KeepAwake(mode: .system)
        expect(!keepAwake.isHolding && ownAssertions().isEmpty, "following the system holds nothing")
        keepAwake.set(.always)
        expect(keepAwake.isHolding && ownAssertions() == ["Dewdesk 保持唤醒"], "always: macOS reports exactly one hold from this process")
        keepAwake.set(.always)
        expect(ownAssertions().count == 1, "re-selecting the same mode never stacks holds")
        keepAwake.set(.onPower)
        expect(keepAwake.isHolding == KeepAwake.isOnExternalPower() && ownAssertions().count == (keepAwake.isHolding ? 1 : 0),
               "on-power mode holds only while plugged in")
        keepAwake.set(.system)
        expect(!keepAwake.isHolding && ownAssertions().isEmpty, "switching back releases the hold")
        expect(KeepAwake.Mode(rawValue: "always") == .always && KeepAwake.Mode(rawValue: "bogus") == nil, "modes round-trip by name")

        // Sleeping on battery despite an agent app's remote-control hold.
        expect(BatterySleeper.shouldSleep(minutes: 15, onBattery: true, idle: 900, holders: ["Claude"])
               && BatterySleeper.shouldSleep(minutes: 15, onBattery: true, idle: 5000, holders: [])
               && !BatterySleeper.shouldSleep(minutes: 15, onBattery: true, idle: 899, holders: [])
               && !BatterySleeper.shouldSleep(minutes: 15, onBattery: false, idle: 5000, holders: ["Claude"])
               && !BatterySleeper.shouldSleep(minutes: 0, onBattery: true, idle: 5000, holders: [])
               && !BatterySleeper.shouldSleep(minutes: 15, onBattery: true, idle: 5000, holders: ["Claude", "音频播放"])
               && !BatterySleeper.shouldSleep(minutes: 15, onBattery: true, idle: .nan, holders: []),
               "battery sleep needs battery power, enough idle time and no hold other than an agent app's")
        var onBattery = true, idle: TimeInterval = 0, holders = ["Claude"], sleeps = 0, dewdeskHolds = false
        let sleeper = BatterySleeper(minutes: 5, environment: .init(onBattery: { onBattery }, idleSeconds: { idle },
            holders: { holders }, sleep: { sleeps += 1 }), schedules: false)
        sleeper.holdsAwake = { dewdeskHolds }
        idle = 200; sleeper.check()
        expect(sleeps == 0, "not idle long enough: nothing happens")
        idle = 301; sleeper.check(); idle = 400; sleeper.check(); idle = 4000; sleeper.check()
        expect(sleeps == 1, "one sleep per absence, however long it lasts")
        idle = 3; sleeper.check(); idle = 310; sleeper.check()
        expect(sleeps == 2, "after someone used the Mac again, the next absence sleeps it again")
        idle = 1; sleeper.check(); onBattery = false; idle = 9000; sleeper.check()
        expect(sleeps == 2, "on power it never forces a sleep")
        onBattery = true; holders = ["Claude", "Zoom"]; sleeper.check()
        expect(sleeps == 2 && sleeper.respectedHolders == ["Zoom"], "a call or playback still keeps the Mac awake")
        holders = ["Claude"]; dewdeskHolds = true; sleeper.check()
        expect(sleeps == 2, "it never fights this app's own keep-awake")
        dewdeskHolds = false; sleeper.set(0); sleeper.check()
        expect(sleeps == 2 && sleeper.minutes == 0, "switched off, sleep is left to macOS")
        sleeper.set(7)
        expect(sleeper.minutes == 0, "only the offered durations are accepted")
        var savedMinutes: [Int] = []
        let quiet = BatterySleeper(minutes: 0, environment: .init(onBattery: { false }, idleSeconds: { 0 },
            holders: { [] }, sleep: {}), schedules: false)
        let menus = CompanionMenus(stateDirectory: folder, keepAwakeMode: .system, batterySleeper: quiet) { _ in }
        menus.saveBatterySleep = { savedMinutes.append($0) }
        let batteryMenu = menus.makeSleepItem().submenu!
        let fifteen = batteryMenu.items.first { $0.title == "闲置 15 分钟后让电脑睡眠" }!
        expect(batteryMenu.items.first { $0.title.hasPrefix("交给系统") }!.state == .on && fifteen.state == .off && fifteen.isEnabled,
               "the sleep menu offers the battery choices and checks the current one")
        _ = fifteen.target!.perform(fifteen.action, with: fifteen)
        menus.menuNeedsUpdate(batteryMenu)
        expect(savedMinutes == [15] && quiet.minutes == 15
               && batteryMenu.items.first { $0.title == "闲置 15 分钟后让电脑睡眠" }!.state == .on,
               "choosing a duration applies it, saves it and shows it on the next open")
        let lark = menus.makeLarkItem().submenu!, sleep = menus.makeSleepItem().submenu!
        try write(["heartbeat": now.timeIntervalSince1970, "enabled": true, "model": "model-a", "models": models],
                  to: directory.appendingPathComponent("status.json"))
        try FileManager.default.removeItem(at: directory.appendingPathComponent("config.json"))
        menus.menuNeedsUpdate(lark)
        let toggle = lark.items.first { $0.title == "监听飞书消息" }!
        expect(toggle.state == .on && toggle.isEnabled, "the listener switch reflects the running service")
        let modelMenu = lark.items.first { $0.title == "判断模型" }!.submenu!
        expect(modelMenu.items.map(\.title) == ["A", "B"] && modelMenu.items[0].state == .on && modelMenu.items[1].state == .off,
               "the model menu lists the service's models and checks the current one")
        _ = modelMenu.items[1].target!.perform(modelMenu.items[1].action, with: modelMenu.items[1])
        _ = toggle.target!.perform(toggle.action, with: toggle)
        menus.menuNeedsUpdate(lark)
        expect(lark.items.first { $0.title == "监听飞书消息" }!.state == .off
               && lark.items.first { $0.title == "判断模型" }!.submenu!.items[1].state == .on,
               "clicking the switch and a model is written and shown on the next open")
        try write(["heartbeat": now.timeIntervalSince1970, "enabled": true, "model": "model-a", "models": models,
                   "usage": ["day": "2026-11-30", "runs": 7, "cost_usd": 0.836], "budgets": [0, 1, 3, 10],
                   "daily_budget_usd": 0, "budget_exhausted": false, "doc_comments": ["state": "needs_setup"]],
                  to: directory.appendingPathComponent("status.json"))
        menus.menuNeedsUpdate(lark)
        expect(lark.items.contains { $0.title == "今日判断 7 次 · 约 $0.84" && !$0.isEnabled },
               "today's judge runs and cost are shown")
        expect(lark.items.contains { $0.title.hasPrefix("文档评论：需先开通") }, "a doc-comment source that needs setup says so")
        let budgetMenu = lark.items.first { $0.title == "每日判断上限" }!.submenu!
        expect(budgetMenu.items.map(\.title) == ["不限", "$1", "$3", "$10"] && budgetMenu.items[0].state == .on,
               "daily cap choices come from the service; no cap is the default")
        _ = budgetMenu.items[2].target!.perform(budgetMenu.items[2].action, with: budgetMenu.items[2])
        menus.menuNeedsUpdate(lark)
        expect(lark.items.first { $0.title == "每日判断上限" }!.submenu!.items[2].state == .on
               && lark.items.contains { $0.title == "今日判断 7 次 · 约 $0.84 / 上限 $3" },
               "choosing a cap is written to the config and shown")
        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: directory.appendingPathComponent("config.json"))) as! [String: Any]
        expect(saved["daily_budget_usd"] as? Int == 3 && saved["enabled"] as? Bool == false && saved["model"] as? String == "model-b",
               "the cap joins the other choices in one config file")
        try write(["heartbeat": now.timeIntervalSince1970, "enabled": true, "models": models, "budgets": [0, 1, 3, 10],
                   "daily_budget_usd": 3, "budget_exhausted": true, "usage": ["runs": 30, "cost_usd": 3.02]],
                  to: directory.appendingPathComponent("status.json"))
        try control.setEnabled(true)
        menus.menuNeedsUpdate(lark)
        expect(lark.items.first?.title.contains("额度已用完") == true, "an exhausted cap is the headline state")
        menus.menuNeedsUpdate(sleep)
        expect(sleep.items.prefix(3).map(\.state) == [.on, .off, .off], "sleep menu checks the current mode")
        _ = sleep.items[2].target!.perform(sleep.items[2].action, with: sleep.items[2])
        expect(ownAssertions().count == 1, "choosing always-awake from the menu takes the hold")
        _ = sleep.items[0].target!.perform(sleep.items[0].action, with: sleep.items[0])
        expect(ownAssertions().isEmpty, "choosing follow-system from the menu releases it")
        print("PASS: \(checks) companion menu, service config and keep-awake checks")
    }
}
