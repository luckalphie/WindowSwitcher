import AppKit
import SwiftUI
import Carbon.HIToolbox
import ApplicationServices
import Darwin
// 相当于窗口查询服务：从 macOS Accessibility（AX）接口读取窗口，再维护本进程内的 MRU 顺序。
final class WindowCatalog {
    private struct AccessibilityWindow {
        let element: AXUIElement
        let title: String
        let subrole: String
        let isModal: Bool
        let hasDefaultButton: Bool
        let hasFullScreenButton: Bool
        let frame: CGRect
    }

    private var history = WindowFocusHistory<WindowIdentity>()
    private var cached: [WindowIdentity: SwitchableWindow] = [:]
    private let queue = DispatchQueue(label: "WindowSwitcher.inventory", qos: .userInitiated)
    private var refreshing = false
    private var needsRefresh = false

    func recordFocusedWindow(_ id: WindowIdentity) {
        history.record(id)
        if cached[id] == nil { refresh() }
    }

    // 扫描期间继续接收焦点。扫描结果只更新候选集，不能覆盖已确认的焦点顺序。
    func refresh() {
        guard !refreshing else {
            needsRefresh = true
            return
        }
        refreshing = true
        let apps = NSWorkspace.shared.runningApplications
        queue.async {
            let windows = self.switchableWindows(apps)
            DispatchQueue.main.async {
                self.cached = Dictionary(windows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                self.history.reconcile(windows.map(\.id))
                self.refreshing = false
                if self.needsRefresh {
                    self.needsRefresh = false
                    self.refresh()
                }
            }
        }
    }

    func snapshot(current: WindowIdentity?, pending: WindowIdentity?, reverse: Bool) -> ([SwitchableWindow], Int) {
        let bounds = currentDisplayBounds()
        let visible = cached.values.filter { window in
            bounds?.contains(CGPoint(x: window.frame.midX, y: window.frame.midY)) ?? true
        }
        let ids = history.snapshot(visible: Set(visible.map(\.id)), pending: pending)
        let index = WindowFocusHistory.initialIndex(ids, current: pending ?? current ?? history.current, reverse: reverse)
        return (ids.compactMap { cached[$0] }, index)
    }

    private func switchableWindows(_ apps: [NSRunningApplication]) -> [SwitchableWindow] {
        // AX 是跨进程 UI 自动化接口；这里类似批量调用各应用的“列出窗口”能力。
        // 不依赖 CG 的 on-screen 列表，避免台前调度隐藏非活动窗口组时遗漏候选。
        apps.flatMap { app -> [SwitchableWindow] in
            let pid = app.processIdentifier
            guard pid != ProcessInfo.processInfo.processIdentifier,
                  app.activationPolicy == .regular,
                  !app.isTerminated else { return [] }
            let appName = app.localizedName ?? ""
            return accessibilityWindows(pid: pid).compactMap { axWindow in
                // DBeaver/SWT 的模态对话框会错误地报为 AXStandardWindow 且 AXModal=false。
                // AXMain 会随焦点切换，不能用于判断；模态对话框稳定表现为有默认操作按钮、无全屏按钮。
                let isUnmarkedDialog = axWindow.hasDefaultButton && !axWindow.hasFullScreenButton
                guard axWindow.subrole == "AXStandardWindow",
                      !axWindow.isModal,
                      !isUnmarkedDialog,
                      !axWindow.frame.isEmpty,
                      axWindow.frame.width > 80,
                      axWindow.frame.height > 50 else { return nil }
                let title = axWindow.title.isEmpty ? appName : axWindow.title
                guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                return SwitchableWindow(
                    id: WindowIdentity(pid: pid, element: axWindow.element),
                    appName: appName,
                    title: title,
                    icon: applicationIcon(for: pid, app: app),
                    frame: axWindow.frame
                )
            }
        }
    }

    private func currentDisplayBounds() -> CGRect? {
        let mouse = CGEvent(source: nil)?.location ?? .zero
        var displayCount: UInt32 = 0
        var displays = [CGDirectDisplayID](repeating: 0, count: 16)
        guard CGGetActiveDisplayList(UInt32(displays.count), &displays, &displayCount) == .success else { return nil }
        for display in displays.prefix(Int(displayCount)) {
            let bounds = CGDisplayBounds(display)
            if bounds.contains(mouse) { return bounds }
        }
        return CGDisplayBounds(CGMainDisplayID())
    }

    private func accessibilityWindows(pid: pid_t) -> [AccessibilityWindow] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return [] }
        return windows.compactMap { window in
            AXUIElementSetMessagingTimeout(window, 0.15)
            guard let frame = axFrame(window) else { return nil }
            var titleValue: CFTypeRef?
            var subroleValue: CFTypeRef?
            var modalValue: CFTypeRef?
            var defaultButtonValue: CFTypeRef?
            var fullScreenButtonValue: CFTypeRef?
            _ = AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &titleValue)
            _ = AXUIElementCopyAttributeValue(window, kAXSubroleAttribute as CFString, &subroleValue)
            _ = AXUIElementCopyAttributeValue(window, kAXModalAttribute as CFString, &modalValue)
            let hasDefaultButton = AXUIElementCopyAttributeValue(
                window,
                kAXDefaultButtonAttribute as CFString,
                &defaultButtonValue
            ) == .success && defaultButtonValue != nil
            let hasFullScreenButton = AXUIElementCopyAttributeValue(
                window,
                kAXFullScreenButtonAttribute as CFString,
                &fullScreenButtonValue
            ) == .success && fullScreenButtonValue != nil
            let title = (titleValue as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return AccessibilityWindow(
                element: window,
                title: title,
                subrole: subroleValue as? String ?? "",
                isModal: (modalValue as? NSNumber)?.boolValue == true,
                hasDefaultButton: hasDefaultButton,
                hasFullScreenButton: hasFullScreenButton,
                frame: frame
            )
        }
    }

    private func axFrame(_ window: AXUIElement) -> CGRect? {
        var positionValue: CFTypeRef?
        var sizeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &positionValue) == .success,
              AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &sizeValue) == .success,
              positionValue != nil,
              sizeValue != nil else { return nil }
        let positionAX = positionValue as! AXValue
        let sizeAX = sizeValue as! AXValue
        var position = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionAX, .cgPoint, &position), AXValueGetValue(sizeAX, .cgSize, &size) else { return nil }
        return CGRect(origin: position, size: size)
    }

    private func applicationIcon(for pid: pid_t, app: NSRunningApplication?) -> NSImage {
        if let icon = app?.icon { return icon }
        if let bundleURL = app?.bundleURL {
            return NSWorkspace.shared.icon(forFile: bundleURL.path)
        }
        if let bundleIdentifier = app?.bundleIdentifier,
           let bundleURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) {
            return NSWorkspace.shared.icon(forFile: bundleURL.path)
        }
        if let executablePath = processPath(pid) {
            var url = URL(fileURLWithPath: executablePath)
            var appURLs: [URL] = []
            while url.path != "/" {
                if url.pathExtension == "app" { appURLs.append(url) }
                url.deleteLastPathComponent()
            }
            if let appURL = appURLs.last {
                return NSWorkspace.shared.icon(forFile: appURL.path)
            }
        }
        return NSImage(named: NSImage.applicationIconName)!
    }

    private func processPath(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(cString: buffer)
    }
}
