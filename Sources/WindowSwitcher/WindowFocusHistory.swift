import Foundation

// 只在主线程更新。保留跨屏焦点历史，展示时再与本次候选窗口取交集。
struct WindowFocusHistory<ID: Hashable> {
    private(set) var recent: [ID] = []
    private var lastSeen: [ID: TimeInterval] = [:]
    private(set) var current: ID?

    mutating func record(_ id: ID, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lastSeen[id] = now
        current = id
        guard recent.first != id else { return }
        recent.removeAll { $0 == id }
        recent.insert(id, at: 0)
    }

    mutating func reconcile(_ available: [ID], now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        // 台前调度可能暂时隐藏窗口，保留 30 秒位置。只在完整扫描后清理历史。
        for id in available { lastSeen[id] = now }
        lastSeen = lastSeen.filter { now - $0.value <= 30 }
        recent.removeAll { lastSeen[$0] == nil }
        if let current, lastSeen[current] == nil { self.current = nil }
        var seen = Set(recent)
        for id in available where seen.insert(id).inserted { recent.append(id) }
    }

    func snapshot(visible: Set<ID>, pending: ID?) -> [ID] {
        var result = recent.filter { visible.contains($0) }
        // 连续快速切换时只对本次快照预排目标，系统确认前不能写入历史。
        if let pending, visible.contains(pending) {
            result.removeAll { $0 == pending }
            result.insert(pending, at: 0)
        }
        return result
    }

    static func initialIndex(_ ids: [ID], current: ID?, reverse: Bool) -> Int {
        guard ids.count > 1 else { return 0 }
        if reverse { return ids.count - 1 }
        return ids.first == current ? 1 : 0
    }
}
