import AppKit
import SwiftUI
import Carbon.HIToolbox
import ApplicationServices
import Darwin
import ServiceManagement
import Sparkle
// 应用协调器：管理菜单栏、全局键盘监听，以及一次 Cmd 按下到松开的切换会话。
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let catalog = WindowCatalog()
    private let panel = OverlayPanel()
    private var tap: CFMachPort?
    private var windows: [SwitchableWindow] = []
    private var selected = 0
    private var sessionActive = false
    private var bypassingFullscreenApplication = false
    private var overlayTimer: Timer?
    private lazy var activation = WindowActivationCoordinator { [weak self] id in
        self?.focusObserver.invalidateReads()
        self?.catalog.recordFocusedWindow(id)
    }
    private lazy var focusObserver: WindowFocusObserver = WindowFocusObserver { [weak self] id in
        self?.activation.observe(id)
    }
    private let overlayDelay: TimeInterval = 0.18
    private var statusItem: NSStatusItem!
    private var launchAtLoginItem: NSMenuItem?
    private lazy var updater = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        _ = updater
        installStatusItem()
        requestAccessibilityPermission()
        focusObserver.onWindowsChanged = { [weak self] in self?.catalog.refresh() }
        focusObserver.start()
        if let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier {
            focusObserver.scheduleRead(pid)
        }
        installEventTap()
        refresh()
    }

    private func requestAccessibilityPermission() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if !AXIsProcessTrustedWithOptions(options) {
            NSLog("WindowSwitcher: Accessibility permission is required for Command+Tab")
        }
    }

    private func installStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "rectangle.on.rectangle", accessibilityDescription: "WindowSwitcher")
            button.image?.isTemplate = true
            button.toolTip = "WindowSwitcher"
        }

        let menu = NSMenu()
        let refreshItem = NSMenuItem(title: "刷新窗口列表", action: #selector(refreshFromMenu), keyEquivalent: "r")
        refreshItem.target = self
        menu.addItem(refreshItem)
        menu.addItem(.separator())

        let launchAtLoginItem = NSMenuItem(title: "开机自动启动", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        launchAtLoginItem.target = self
        menu.addItem(launchAtLoginItem)
        self.launchAtLoginItem = launchAtLoginItem
        updateLaunchAtLoginMenuItem()
        menu.addItem(.separator())

        let accessibilityItem = NSMenuItem(title: "打开辅助功能设置", action: #selector(openAccessibilitySettings), keyEquivalent: "")
        accessibilityItem.target = self
        menu.addItem(accessibilityItem)
        menu.addItem(.separator())

        let aboutItem = NSMenuItem(title: "关于 Window Switcher", action: #selector(showAbout), keyEquivalent: "")
        aboutItem.target = self
        menu.addItem(aboutItem)

        let updateItem = NSMenuItem(title: "检查更新…", action: #selector(checkForUpdates), keyEquivalent: "")
        updateItem.target = self
        menu.addItem(updateItem)

        let quitItem = NSMenuItem(title: "退出 WindowSwitcher", action: #selector(quitFromMenu), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
        menu.delegate = self
        statusItem.menu = menu
    }

    @objc private func refreshFromMenu() { refresh() }

    @objc private func checkForUpdates() {
        updater.checkForUpdates(nil)
    }

    @objc private func showAbout() {
        // 系统关于窗口从应用的 Info.plist 读取版本，保持与打包版本一致。
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(nil)
    }

    @objc private func openAccessibilitySettings() {
        openSettings(anchor: "Privacy_Accessibility")
    }

    // SMAppService 由 macOS 维护登录项状态；不需要在 UserDefaults 中另存一份开关。
    @objc private func toggleLaunchAtLogin() {
        let loginItemService = SMAppService.mainApp
        do {
            switch loginItemService.status {
            case .enabled, .requiresApproval:
                try loginItemService.unregister()
            case .notRegistered, .notFound:
                try loginItemService.register()
            @unknown default:
                return
            }
        } catch {
            NSLog("WindowSwitcher: unable to update launch-at-login setting: %@", error.localizedDescription)
            let alert = NSAlert()
            alert.messageText = "无法修改开机自动启动"
            alert.informativeText = "请确认应用已安装到“应用程序”目录后重试。\n\(error.localizedDescription)"
            alert.alertStyle = .warning
            alert.runModal()
        }
        updateLaunchAtLoginMenuItem()
    }

    // 用户也可能在系统设置中修改登录项，所以每次展开菜单时重新读取系统状态。
    func menuNeedsUpdate(_ menu: NSMenu) {
        updateLaunchAtLoginMenuItem()
    }

    private func updateLaunchAtLoginMenuItem() {
        let status = SMAppService.mainApp.status
        launchAtLoginItem?.state = switch status {
        case .enabled, .requiresApproval: .on
        case .notRegistered, .notFound: .off
        @unknown default: .off
        }
    }

    private func openSettings(anchor: String) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func quitFromMenu() {
        NSApp.terminate(nil)
    }
    private func refresh() { catalog.refresh() }
    private func installEventTap() {
        let types: [CGEventType] = [.keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown]
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            let delegate = Unmanaged<AppDelegate>.fromOpaque(refcon!).takeUnretainedValue()
            return delegate.handle(type: type, event: event)
        }
        tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask, callback: callback, userInfo: Unmanaged.passUnretained(self).toOpaque())
        if tap == nil { NSLog("WindowSwitcher: unable to install event tap; enable Accessibility permission for WindowSwitcher.app") }
        if let tap { let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0); CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes); CGEvent.tapEnable(tap: tap, enable: true) }
    }
    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            // AX 查询偶发阻塞时，macOS 会停用事件监听；立即恢复，避免 Cmd+Tab 永久失效。
            NSLog("WindowSwitcher: event tap was disabled; re-enabling it")
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }

        if type == .leftMouseDown || type == .rightMouseDown {
            // 点击发生在系统更新焦点之前，只让旧确认失效，实际顺序仍由窗口焦点决定。
            activation.cancel()
            focusObserver.invalidateReads()
            return Unmanaged.passUnretained(event)
        }

        let startedAt = CFAbsoluteTimeGetCurrent()
        defer {
            let duration = CFAbsoluteTimeGetCurrent() - startedAt
            if duration > 0.1 {
                NSLog("WindowSwitcher: hotkey event processing took %.0f ms", duration * 1_000)
            }
        }
        let flags = event.flags
        if type == .flagsChanged {
            if !flags.contains(.maskCommand) {
                bypassingFullscreenApplication = false
                if sessionActive {
                    finish()
                    return nil
                }
            }
            return Unmanaged.passUnretained(event)
        }
        guard type == .keyDown, flags.contains(.maskCommand),
              event.getIntegerValueField(.keyboardEventKeycode) == 48 else { return Unmanaged.passUnretained(event) }
        if bypassingFullscreenApplication { return Unmanaged.passUnretained(event) }
        let reverse = flags.contains(.maskShift)
        if sessionActive {
            cycleSelection(reverse: reverse)
            if panel.isVisible { showPanel() }
            return nil
        }

        // 第一次 Tab 才冻结候选顺序。后台通知只影响下一轮切换。
        let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let current = pid.flatMap(WindowFocusObserver.focusedWindow)
        if let current, isFullscreen(current.element) {
            bypassingFullscreenApplication = true
            return Unmanaged.passUnretained(event)
        }
        if let current {
            activation.observe(current)
        }
        (windows, selected) = catalog.snapshot(current: current, pending: activation.target, reverse: reverse)
        refresh()
        guard !windows.isEmpty else { return Unmanaged.passUnretained(event) }
        sessionActive = true
        scheduleOverlay()
        return nil
    }

    private func scheduleOverlay() {
        overlayTimer?.invalidate()
        overlayTimer = Timer.scheduledTimer(withTimeInterval: overlayDelay, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.overlayTimer = nil
            guard self.sessionActive else { return }
            self.showPanel()
        }
    }

    private func showPanel() {
        guard !windows.isEmpty else { return }
        panel.show(windows: windows, selected: selected) { [weak self] index in
            self?.selectFromMouse(index)
        }
    }

    private func cycleSelection(reverse: Bool) {
        guard !windows.isEmpty else { return }
        let count = windows.count
        selected = reverse ? (selected - 1 + count) % count : (selected + 1) % count
    }

    private func finish() {
        overlayTimer?.invalidate()
        overlayTimer = nil
        panel.orderOut(nil)
        sessionActive = false
        guard windows.indices.contains(selected) else { return }
        focusObserver.invalidateReads()
        activation.activate(windows[selected])
    }

    private func selectFromMouse(_ index: Int) {
        guard sessionActive, windows.indices.contains(index) else { return }
        selected = index
        finish()
    }

    private func isFullscreen(_ window: AXUIElement) -> Bool {
        AXUIElementSetMessagingTimeout(window, 0.05)
        var value: CFTypeRef?
        if AXUIElementCopyAttributeValue(window, "AXFullScreen" as CFString, &value) == .success,
           let fullscreen = value as? NSNumber { return fullscreen.boolValue }
        guard let bounds = currentDisplayBounds(), let frame = axFrame(window) else { return false }
        let tolerance: CGFloat = 8
        return abs(frame.minX - bounds.minX) <= tolerance &&
            abs(frame.minY - bounds.minY) <= tolerance &&
            abs(frame.width - bounds.width) <= tolerance &&
            abs(frame.height - bounds.height) <= tolerance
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

    private func axFrame(_ window: AXUIElement) -> CGRect? {
        var positionValue: CFTypeRef?
        var sizeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &positionValue) == .success,
              AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &sizeValue) == .success,
              let positionValue,
              let sizeValue else { return nil }
        let positionAX = positionValue as! AXValue
        let sizeAX = sizeValue as! AXValue
        var position = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionAX, .cgPoint, &position), AXValueGetValue(sizeAX, .cgSize, &size) else { return nil }
        return CGRect(origin: position, size: size)
    }
}
