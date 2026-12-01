import AppKit
import IOKit.ps
import IOKit.pwr_mgt

/// Whether this app asks macOS to stay awake. It can only add a hold of its
/// own; it never overrides the system's sleep settings or other apps' holds,
/// so the menu also names whoever else is currently preventing idle sleep.
final class KeepAwake {
    enum Mode: String, Codable, CaseIterable {
        case system, onPower, always

        var title: String {
            switch self {
            case .system: return "跟随系统设置（不额外保持唤醒）"
            case .onPower: return "接电源时保持唤醒"
            case .always: return "始终保持唤醒（电池也不睡眠）"
            }
        }
    }

    private(set) var mode: Mode
    private var assertion: IOPMAssertionID = IOPMAssertionID(0)
    private var timer: Timer?
    var isHolding: Bool { assertion != 0 }

    init(mode: Mode) {
        self.mode = mode
        apply()
        // Plugging in or unplugging changes what `.onPower` should do.
        let timer = Timer(timeInterval: 15, repeats: true) { [weak self] _ in self?.apply() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    deinit { timer?.invalidate(); release() }

    func set(_ mode: Mode) {
        self.mode = mode
        apply()
    }

    private func apply() {
        let wanted = mode == .always || (mode == .onPower && Self.isOnExternalPower())
        if wanted, assertion == 0 {
            var id = IOPMAssertionID(0)
            // Idle *system* sleep only: the display may still sleep, and
            // closing the lid still sleeps the Mac.
            let result = IOPMAssertionCreateWithName("PreventUserIdleSystemSleep" as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn), "Dewdesk 保持唤醒" as CFString, &id)
            if result == kIOReturnSuccess { assertion = id }
        } else if !wanted {
            release()
        }
    }

    private func release() {
        guard assertion != 0 else { return }
        IOPMAssertionRelease(assertion)
        assertion = IOPMAssertionID(0)
    }

    static func isOnExternalPower() -> Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return true }
        return (type as String) == kIOPMACPowerKey
    }

    /// Other processes currently preventing idle system sleep, for display.
    static func otherHolders() -> [String] {
        var raw: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&raw) == kIOReturnSuccess,
              let byProcess = raw?.takeRetainedValue() as? [NSNumber: [[String: Any]]] else { return [] }
        let blocking: Set<String> = ["PreventUserIdleSystemSleep", "NoIdleSleepAssertion", "PreventSystemSleep"]
        let own = ProcessInfo.processInfo.processIdentifier
        var names: [String] = []
        for (pid, assertions) in byProcess where pid.int32Value != own {
            let held = assertions.contains { assertion in
                guard let type = assertion["AssertType"] as? String, blocking.contains(type) else { return false }
                return (assertion["AssertLevel"] as? NSNumber)?.intValue != 0
            }
            guard held else { continue }
            var name = (assertions.first?["Process Name"] as? String)
                ?? NSRunningApplication(processIdentifier: pid.int32Value)?.localizedName ?? "pid \(pid)"
            // powerd's "prevent sleep while display is on" is ordinary system behavior.
            if name == "powerd" { continue }
            if name == "coreaudiod" { name = "音频播放" }
            if let helper = name.range(of: " Helper") { name = String(name[..<helper.lowerBound]) }
            if !names.contains(name) { names.append(name) }
        }
        return names.sorted()
    }
}

/// Optional companion: a separately installed local service that watches the
/// user's Lark chats and files todos as pending notes. The app never runs it;
/// it reads the service's status file and writes a two-field config file that
/// the service re-reads within seconds.
struct LarkTodoControl {
    struct Model: Equatable { let id: String; let name: String }
    struct Status {
        var alive = false
        var enabled = true
        var judging = false
        var model: String?
        var models: [Model] = []
        var lastPoll: String?
        var lastError: String?
        var lastJudgeSummary: String?
        /// Today's judge runs and their cost at API prices, as the service counts them.
        var usageRuns = 0
        var usageCost = 0.0
        /// Daily cap in USD; 0 means no cap. `budgets` are the choices the service accepts.
        var budget = 0
        var budgets: [Int] = []
        var budgetExhausted = false
        /// "listening", "needs_setup", "stopped" or nil when the service does not report it.
        var docComments: String?
    }

    let directory: URL
    private var statusURL: URL { directory.appendingPathComponent("status.json") }
    private var configURL: URL { directory.appendingPathComponent("config.json") }
    private static let maximumFileSize = 262_144

    private func object(at url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url), data.count <= Self.maximumFileSize else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// nil when the service has never run on this Mac.
    func status(now: Date = Date()) -> Status? {
        guard let raw = object(at: statusURL) else { return nil }
        var status = Status()
        // A judge run may hold the loop for several minutes; allow for that.
        if let beat = (raw["heartbeat"] as? NSNumber)?.doubleValue {
            status.alive = now.timeIntervalSince1970 - beat < 20 * 60
        }
        status.judging = raw["judging"] as? Bool ?? false
        status.models = (raw["models"] as? [[String: Any]] ?? []).compactMap { entry in
            guard let id = entry["id"] as? String, let name = entry["name"] as? String,
                  !id.isEmpty, id.count <= 80, name.count <= 80 else { return nil }
            return Model(id: id, name: name)
        }
        status.model = raw["model"] as? String
        status.enabled = raw["enabled"] as? Bool ?? true
        if let usage = raw["usage"] as? [String: Any] {
            status.usageRuns = (usage["runs"] as? NSNumber)?.intValue ?? 0
            status.usageCost = (usage["cost_usd"] as? NSNumber)?.doubleValue ?? 0
        }
        status.budgets = (raw["budgets"] as? [NSNumber] ?? []).map(\.intValue).filter { (0...1000).contains($0) }
        status.budget = (raw["daily_budget_usd"] as? NSNumber)?.intValue ?? 0
        status.budgetExhausted = raw["budget_exhausted"] as? Bool ?? false
        status.docComments = (raw["doc_comments"] as? [String: Any])?["state"] as? String
        // The config file is the user's latest choice; the status file lags it by a few seconds.
        if let config = object(at: configURL) {
            if let budget = (config["daily_budget_usd"] as? NSNumber)?.intValue, status.budgets.contains(budget) {
                status.budget = budget
            }
            if let enabled = config["enabled"] as? Bool { status.enabled = enabled }
            if let model = config["model"] as? String, status.models.contains(where: { $0.id == model }) {
                status.model = model
            }
        }
        if let poll = raw["last_poll"] as? String { status.lastPoll = Self.clock(poll) }
        if let error = raw["last_poll_error"] as? [String: Any] { status.lastError = error["error"] as? String }
        if let judge = raw["last_judge"] as? [String: Any], let summary = judge["summary"] as? String,
           !summary.isEmpty {
            status.lastJudgeSummary = String(summary.prefix(48))
        }
        return status
    }

    func setEnabled(_ enabled: Bool) throws { try update { $0["enabled"] = enabled } }
    func setModel(_ id: String) throws { try update { $0["model"] = id } }
    func setBudget(_ usd: Int) throws { try update { $0["daily_budget_usd"] = usd } }

    private func update(_ change: (inout [String: Any]) -> Void) throws {
        var config = object(at: configURL) ?? [:]
        change(&config)
        let data = try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys])
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: configURL, options: .atomic)
    }

    /// "2026-11-30T17:41:48-08:00" → "17:41"
    private static func clock(_ iso: String) -> String {
        guard let t = iso.firstIndex(of: "T") else { return iso }
        return String(iso[iso.index(after: t)...].prefix(5))
    }
}

/// The "飞书待办监听" and "电脑休眠" submenus, shared by the menu bar and the
/// status item. Contents are rebuilt each time a menu opens, so they always
/// show the service's and the system's current state.
final class CompanionMenus: NSObject, NSMenuDelegate {
    private let lark: LarkTodoControl
    private let keepAwake: KeepAwake
    private let saveKeepAwake: (KeepAwake.Mode) -> Void
    private var larkMenus: [NSMenu] = []
    private var sleepMenus: [NSMenu] = []

    init(stateDirectory: URL, keepAwakeMode: KeepAwake.Mode, saveKeepAwake: @escaping (KeepAwake.Mode) -> Void) {
        lark = LarkTodoControl(directory: stateDirectory.appendingPathComponent("LarkTodo"))
        keepAwake = KeepAwake(mode: keepAwakeMode)
        self.saveKeepAwake = saveKeepAwake
    }

    func makeLarkItem() -> NSMenuItem {
        let item = NSMenuItem(title: "飞书待办监听", action: nil, keyEquivalent: "")
        let menu = NSMenu(title: item.title)
        menu.autoenablesItems = false
        menu.delegate = self
        larkMenus.append(menu)
        item.submenu = menu
        populateLark(menu)
        return item
    }

    func makeSleepItem() -> NSMenuItem {
        let item = NSMenuItem(title: "电脑休眠", action: nil, keyEquivalent: "")
        let menu = NSMenu(title: item.title)
        menu.autoenablesItems = false
        menu.delegate = self
        sleepMenus.append(menu)
        item.submenu = menu
        populateSleep(menu)
        return item
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        if larkMenus.contains(where: { $0 === menu }) { populateLark(menu) }
        if sleepMenus.contains(where: { $0 === menu }) { populateSleep(menu) }
    }

    private func info(_ title: String, in menu: NSMenu) {
        let item = menu.addItem(withTitle: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
    }

    private func populateLark(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let status = lark.status() else {
            info("尚未安装监听服务", in: menu)
            info("在 Claude Code 里说「开始飞书监听」即可安装", in: menu)
            return
        }
        if !status.alive {
            info("监听服务没有在运行", in: menu)
            info("在 Claude Code 里说「飞书监听状态」排查", in: menu)
        } else if !status.enabled {
            info("已暂停，不读取飞书消息", in: menu)
        } else if status.budgetExhausted && status.budget > 0 {
            info("今日判断额度已用完，明天继续（消息先存着）", in: menu)
        } else if status.judging {
            info("正在判断新消息…", in: menu)
        } else if let error = status.lastError {
            info("读取飞书失败：\(error.prefix(40))", in: menu)
        } else {
            info("运行中" + (status.lastPoll.map { " · 上次检查 \($0)" } ?? ""), in: menu)
        }
        if let summary = status.lastJudgeSummary { info("最近：\(summary)", in: menu) }
        info(String(format: "今日判断 %d 次 · 约 $%.2f", status.usageRuns, status.usageCost)
             + (status.budget > 0 ? " / 上限 $\(status.budget)" : ""), in: menu)
        switch status.docComments {
        case "listening": info("文档评论：监听中", in: menu)
        case "needs_setup": info("文档评论：需先开通，在 Claude Code 里说「开通文档评论监听」", in: menu)
        default: break
        }
        menu.addItem(.separator())
        let toggle = menu.addItem(withTitle: "监听飞书消息", action: #selector(toggleLark(_:)), keyEquivalent: "")
        toggle.target = self
        toggle.state = status.enabled ? .on : .off
        toggle.representedObject = !status.enabled
        guard !status.models.isEmpty else { return }
        let modelItem = menu.addItem(withTitle: "判断模型", action: nil, keyEquivalent: "")
        let models = NSMenu(title: modelItem.title)
        models.autoenablesItems = false
        for model in status.models {
            let entry = models.addItem(withTitle: model.name, action: #selector(chooseModel(_:)), keyEquivalent: "")
            entry.target = self
            entry.representedObject = model.id
            entry.state = model.id == status.model ? .on : .off
        }
        modelItem.submenu = models
        guard !status.budgets.isEmpty else { return }
        let budgetItem = menu.addItem(withTitle: "每日判断上限", action: nil, keyEquivalent: "")
        let budgets = NSMenu(title: budgetItem.title)
        budgets.autoenablesItems = false
        for usd in status.budgets {
            let entry = budgets.addItem(withTitle: usd == 0 ? "不限" : "$\(usd)", action: #selector(chooseBudget(_:)), keyEquivalent: "")
            entry.target = self
            entry.representedObject = usd
            entry.state = usd == status.budget ? .on : .off
        }
        budgetItem.submenu = budgets
    }

    private func populateSleep(_ menu: NSMenu) {
        menu.removeAllItems()
        for mode in KeepAwake.Mode.allCases {
            let item = menu.addItem(withTitle: mode.title, action: #selector(chooseKeepAwake(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            item.state = mode == keepAwake.mode ? .on : .off
        }
        menu.addItem(.separator())
        info(keepAwake.isHolding ? "Dewdesk 正在让电脑保持唤醒" : "Dewdesk 没有阻止电脑睡眠", in: menu)
        let others = KeepAwake.otherHolders()
        if !others.isEmpty {
            info("其他正在阻止睡眠的：" + others.prefix(4).joined(separator: "、"), in: menu)
        }
        info("合上盖子仍会睡眠；闲置多久睡眠由系统设置决定", in: menu)
    }

    @objc private func toggleLark(_ sender: NSMenuItem) {
        guard let enabled = sender.representedObject as? Bool else { return }
        try? lark.setEnabled(enabled)
    }

    @objc private func chooseModel(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        try? lark.setModel(id)
    }

    @objc private func chooseBudget(_ sender: NSMenuItem) {
        guard let usd = sender.representedObject as? Int else { return }
        try? lark.setBudget(usd)
    }

    @objc private func chooseKeepAwake(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let mode = KeepAwake.Mode(rawValue: raw) else { return }
        keepAwake.set(mode)
        saveKeepAwake(mode)
    }
}
