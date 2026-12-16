import Foundation

/// Codex and Claude Code in one room. Each agent keeps its own read-only
/// source; this one merges what they show onto the same six screens, by the
/// same rule each uses alone: running, then waiting, then failed, then the
/// rest, and a screen keeps its session for as long as it stays in view.
final class CombinedLiveTaskSource: TaskSource {
    private(set) var snapshot: SceneSnapshot
    var onChange: (() -> Void)?
    let parts: [CodexLiveTaskSource]
    /// Completions counted before this launch today; the parts count from zero.
    private var restoredCompletions = 0

    var isConnected: Bool { parts.contains(where: \.isConnected) }
    var totalSessionCount: Int { parts.reduce(0) { $0 + $1.totalSessionCount } }
    var connectionMessage: String {
        parts.map { "\($0.origin.agentName)：\($0.connectionMessage)" }.joined(separator: "\n")
    }

    init(snapshot seed: SceneSnapshot = .empty(), parts: [CodexLiveTaskSource]) {
        self.parts = parts
        var initial = SceneSnapshot.empty()
        initial.mode = seed.mode
        initial.preferredPosture = seed.preferredPosture
        if seed.taskOrigin == .live, let day = seed.summaryDay,
           Calendar.autoupdatingCurrent.isDate(day, inSameDayAs: Date()) {
            restoredCompletions = seed.completedToday ?? 0
            initial.summaryDay = day
        }
        initial.taskOrigin = .live
        initial.isOnline = false
        initial.totalSessionCount = 0
        snapshot = initial
        for part in parts {
            part.onChange = { [weak self] in self?.merge(at: Date()) }
        }
        merge(at: Date(), notify: false)
    }

    func chatLink(for taskID: String) -> URL? {
        parts.lazy.compactMap { $0.chatLink(for: taskID) }.first
    }

    func start() { parts.forEach { $0.start() } }

    func stop() {
        parts.forEach { $0.stop() }
        merge(at: Date(), notify: false)
    }

    func tick(at now: Date) {
        parts.forEach { $0.tick(at: now) }
        merge(at: now, notify: false)
    }

    func setMode(_ mode: EmployeeMode, at now: Date = Date()) {
        for part in parts {
            let callback = part.onChange
            part.onChange = nil
            part.setMode(mode, at: now)
            part.onChange = callback
        }
        snapshot.mode = mode
        if mode == .standing { snapshot.preferredPosture = .standing }
        if mode == .sitting { snapshot.preferredPosture = .sitting }
        merge(at: now)
    }

    private func merge(at now: Date, notify: Bool = true) {
        let calendar = Calendar.autoupdatingCurrent
        if snapshot.summaryDay.map({ !calendar.isDate($0, inSameDayAs: now) }) ?? true {
            snapshot.summaryDay = calendar.startOfDay(for: now)
            restoredCompletions = 0
        }
        snapshot.completedToday = min(1_000_000, restoredCompletions + parts.reduce(0) { $0 + ($1.snapshot.completedToday ?? 0) })
        snapshot.totalSessionCount = totalSessionCount
        snapshot.isOnline = isConnected
        snapshot.sourceMessage = String(connectionMessage.prefix(240))
        snapshot.updatedAt = now
        snapshot.demoRunning = false

        func rank(_ status: TaskStatus) -> Int {
            switch status {
            case .running: return 0
            case .waiting: return 1
            case .failed: return 2
            case .completed, .idle: return 3
            }
        }
        let previousSlots = Dictionary(snapshot.tasks.map { ($0.id, $0.slot) }, uniquingKeysWith: { a, _ in a })
        var seen = Set<String>()
        let all = parts.flatMap { part in part.snapshot.tasks.map { task -> WorkplaceTask in
            var task = task; task.origin = task.origin ?? part.origin; return task
        } }.filter { seen.insert($0.id).inserted }
        var selected = Array(all.sorted {
            if rank($0.status) != rank($1.status) { return rank($0.status) < rank($1.status) }
            let a = previousSlots[$0.id] ?? 99, b = previousSlots[$1.id] ?? 99
            if a != b { return a < b }
            return $0.id < $1.id
        }.prefix(6))
        var used = Set(selected.compactMap { previousSlots[$0.id] })
        for index in selected.indices {
            if let slot = previousSlots[selected[index].id] { selected[index].slot = slot }
            else if let free = (0..<6).first(where: { !used.contains($0) }) {
                selected[index].slot = free
                used.insert(free)
            }
        }
        snapshot.tasks = selected.sorted { $0.slot < $1.slot }
        let unfinished = all.contains { [.running, .waiting, .failed].contains($0.status) }
        if unfinished { snapshot.lastWorkEndedAt = nil }
        else if snapshot.lastWorkEndedAt == nil { snapshot.lastWorkEndedAt = now }
        if notify { onChange?() }
    }
}
