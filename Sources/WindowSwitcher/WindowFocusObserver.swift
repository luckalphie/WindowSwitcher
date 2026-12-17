import AppKit
import ApplicationServices

// 每个应用一个观察者，主线程串行接收通知，后台只负责补读。
final class WindowFocusObserver {
    var onWindowsChanged: (() -> Void)?
    private var refreshTask: DispatchWorkItem?
    private var observers: [pid_t: AXObserver] = [:]
    private var workspaceTokens: [NSObjectProtocol] = []
    private var pendingReads: [pid_t: UUID] = [:]
    private let readQueue = DispatchQueue(label: "WindowSwitcher.focusReads", qos: .userInitiated, attributes: .concurrent)
    private let onFocus: (WindowIdentity) -> Void

    private let frontPID: () -> pid_t?
    private let readFocus: (pid_t) -> WindowIdentity?

    init(frontPID: @escaping () -> pid_t? = { NSWorkspace.shared.frontmostApplication?.processIdentifier },
         readFocus: @escaping (pid_t) -> WindowIdentity? = WindowFocusObserver.focusedWindow,
         onFocus: @escaping (WindowIdentity) -> Void) {
        self.frontPID = frontPID
        self.readFocus = readFocus
        self.onFocus = onFocus
    }

    func start() {
        for app in NSWorkspace.shared.runningApplications { observe(app) }
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didWakeNotification] {
            workspaceTokens.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                self.invalidateReads()
                for app in NSWorkspace.shared.runningApplications { self.observe(app) }
                self.onWindowsChanged?()
            })
        }
        workspaceTokens.append(center.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] notification in
            if let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
                self?.observe(app)
                self?.onWindowsChanged?()
            }
        })
        workspaceTokens.append(center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] notification in
            if let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
                self?.remove(app.processIdentifier)
                self?.onWindowsChanged?()
            }
        })
        workspaceTokens.append(center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] notification in
            if let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
                self?.onWindowsChanged?()
                guard NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else { return }
                self?.observe(app)
                self?.scheduleRead(app.processIdentifier)
            }
        })
    }

    // 同一进程内较新的焦点才会使旧查询失效。后台应用的通知不会抢占前台查询。
    func scheduleRead(_ pid: pid_t) {
        guard frontPID() == pid else { return }
        let token = UUID()
        pendingReads[pid] = token
        readQueue.async { [weak self, readFocus] in
            let id = readFocus(pid)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.pendingReads[pid] == token else { return }
                self.pendingReads[pid] = nil
                if let id, self.frontPID() == pid {
                    self.onFocus(id)
                }
            }
        }
    }

    func invalidateReads() {
        pendingReads.removeAll()
    }

    static func focusedWindow(_ pid: pid_t) -> WindowIdentity? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.08)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return WindowIdentity(pid: pid, element: value as! AXUIElement)
    }

    private func observe(_ app: NSRunningApplication, attempt: Int = 0) {
        let pid = app.processIdentifier
        guard !app.isTerminated, app.activationPolicy == .regular, pid != ProcessInfo.processInfo.processIdentifier, observers[pid] == nil else { return }
        var observer: AXObserver?
        defer {
            if observers[pid] == nil && attempt < 3 {
                DispatchQueue.main.asyncAfter(deadline: .now() + Double(attempt + 1)) { [weak self] in
                    self?.observe(app, attempt: attempt + 1)
                }
            }
        }
        let callback: AXObserverCallback = { _, element, name, context in
            guard let context else { return }
            let owner = Unmanaged<WindowFocusObserver>.fromOpaque(context).takeUnretainedValue()
            if name as String != kAXFocusedWindowChangedNotification && name as String != kAXMainWindowChangedNotification {
                owner.scheduleRefresh()
                return
            }
            var pid: pid_t = 0
            guard AXUIElementGetPid(element, &pid) == .success else { return }
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
            if name as String == kAXFocusedWindowChangedNotification {
                // 个别应用发送的是应用对象，需要补读具体窗口。
                if CFEqual(element, AXUIElementCreateApplication(pid)) {
                    owner.scheduleRead(pid)
                } else {
                    owner.pendingReads[pid] = nil
                    owner.onFocus(WindowIdentity(pid: pid, element: element))
                }
            } else {
                owner.scheduleRead(pid)
            }
        }
        guard AXObserverCreate(pid, callback, &observer) == .success, let observer else { return }
        let element = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(element, 0.1)
        let context = Unmanaged.passUnretained(self).toOpaque()
        var subscribed = false
        for name in [kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification] {
            let result = AXObserverAddNotification(observer, element, name as CFString, context)
            subscribed = subscribed || result == .success || result == .notificationAlreadyRegistered
        }
        guard subscribed else { return }
        for name in [kAXWindowCreatedNotification, kAXUIElementDestroyedNotification, kAXWindowMovedNotification, kAXWindowResizedNotification] {
            _ = AXObserverAddNotification(observer, element, name as CFString, context)
        }
        observers[pid] = observer
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }

    // 拖动和缩放会连续触发通知，合并为一次后台扫描。
    private func scheduleRefresh() {
        refreshTask?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.onWindowsChanged?() }
        refreshTask = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: work)
    }

    private func remove(_ pid: pid_t) {
        pendingReads[pid] = nil
        if let observer = observers.removeValue(forKey: pid) {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
    }

    deinit {
        for token in workspaceTokens { NSWorkspace.shared.notificationCenter.removeObserver(token) }
        for pid in Array(observers.keys) { remove(pid) }
    }
}
