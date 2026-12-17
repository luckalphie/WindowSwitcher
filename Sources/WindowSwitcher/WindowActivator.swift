import AppKit
import ApplicationServices

final class WindowActivator {
    func activate(_ window: SwitchableWindow) {
        guard let app = NSRunningApplication(processIdentifier: window.pid) else { return }
        // 同应用内只切窗口，避免台前调度重新排列整个应用组。
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != window.pid {
            app.activate(options: [.activateIgnoringOtherApps])
        }
        let element = window.id.element
        let raised = AXUIElementPerformAction(element, kAXRaiseAction as CFString)
        let main = AXUIElementSetAttributeValue(element, kAXMainAttribute as CFString, true as CFTypeRef)
        let focused = AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, true as CFTypeRef)
        if raised != .success && main != .success && focused != .success {
            NSLog("WindowSwitcher: focus request failed pid=%d raise=%d main=%d focus=%d",
                  window.pid, raised.rawValue, main.rawValue, focused.rawValue)
        }
    }
}
