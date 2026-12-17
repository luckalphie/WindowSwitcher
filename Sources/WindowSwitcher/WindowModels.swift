import AppKit
import SwiftUI
import Carbon.HIToolbox
import ApplicationServices
import Darwin
// CFHash 只用于定位哈希桶，碰撞时再由 CFEqual 判断是否为同一个 AX 窗口。
struct WindowIdentity: Hashable {
    let pid: pid_t
    let element: AXUIElement

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.pid == rhs.pid && CFEqual(lhs.element, rhs.element)
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(pid)
        hasher.combine(CFHash(element))
    }
}

// 业务层窗口 DTO：Catalog 负责组装，UI 负责展示，Activator 负责按此对象激活窗口。
struct SwitchableWindow: Identifiable, Hashable {
    let id: WindowIdentity
    let appName: String
    let title: String
    var pid: pid_t { id.pid }
    let icon: NSImage
    let frame: CGRect

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}
