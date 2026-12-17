import AppKit
import ApplicationServices

// 每次切换独立确认。普通 AX 通知不能取消回读，只有新的切换或确认后的焦点可以结束请求。
final class WindowActivationCoordinator {
    private let activator = WindowActivator()
    private let onConfirmed: (WindowIdentity) -> Void
    private(set) var target: WindowIdentity?
    private var sourcePID: pid_t?
    private var generation = 0

    init(onConfirmed: @escaping (WindowIdentity) -> Void) {
        self.onConfirmed = onConfirmed
    }

    func activate(_ window: SwitchableWindow) {
        begin(window.id, source: NSWorkspace.shared.frontmostApplication?.processIdentifier)
        activator.activate(window)
        verify(generation, attempt: 0)
    }

    func begin(_ id: WindowIdentity, source: pid_t?) {
        generation += 1
        sourcePID = source
        target = id
    }

    func observe(_ id: WindowIdentity, finalRead: Bool = false) {
        // 切换期间目标应用可能先返回旧窗口，来源应用也可能暂时仍在前台。
        if let target, target != id, !finalRead, id.pid == target.pid || id.pid == sourcePID {
            return
        }
        cancel()
        onConfirmed(id)
    }

    func cancel() {
        generation += 1
        target = nil
        sourcePID = nil
    }

    private func verify(_ request: Int, attempt: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + (attempt == 0 ? 0 : 0.1)) { [weak self] in
            guard let self, request == self.generation else { return }
            let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier
            DispatchQueue.global(qos: .userInitiated).async {
                let result = pid.flatMap(WindowFocusObserver.focusedWindow)
                DispatchQueue.main.async {
                    guard request == self.generation else { return }
                    if let result, result.pid == NSWorkspace.shared.frontmostApplication?.processIdentifier {
                        self.observe(result, finalRead: attempt == 3)
                    }
                    guard self.target != nil else { return }
                    if attempt < 3 {
                        self.verify(request, attempt: attempt + 1)
                    } else {
                        self.cancel()
                    }
                }
            }
        }
    }
}
