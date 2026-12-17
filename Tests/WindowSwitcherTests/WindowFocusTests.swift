import XCTest
import ApplicationServices
@testable import WindowSwitcher

final class WindowFocusTests: XCTestCase {
    func testBackgroundRequestCannotInvalidateForegroundRead() {
        let id = WindowIdentity(pid: 1, element: AXUIElementCreateApplication(1))
        let delivered = expectation(description: "前台窗口回调")
        let observer = WindowFocusObserver(frontPID: { 1 }, readFocus: { pid in
            XCTAssertEqual(pid, 1)
            return id
        }) { result in
            XCTAssertEqual(result, id)
            delivered.fulfill()
        }
        observer.scheduleRead(1)
        observer.scheduleRead(2)
        withExtendedLifetime(observer) { wait(for: [delivered], timeout: 1) }
    }

    func testMouseSwitchWithinAppPreservesPreviousWindow() {
        var history = WindowFocusHistory<String>()
        history.reconcile(["A", "B2", "B1"])
        for id in ["A", "B1", "B2", "B2"] { history.record(id) }
        let ids = history.snapshot(visible: ["A", "B1", "B2"], pending: nil)
        XCTAssertEqual(ids, ["B2", "B1", "A"])
        XCTAssertEqual(ids[WindowFocusHistory.initialIndex(ids, current: history.current, reverse: false)], "B1")
    }

    func testDisplayFilteringAndTemporaryAbsence() {
        var history = WindowFocusHistory<String>()
        for id in ["A", "B", "C"] { history.record(id, now: 0) }
        history.reconcile(["C", "A"], now: 10)
        let visible = history.snapshot(visible: ["A", "B"], pending: nil)
        XCTAssertEqual(visible, ["B", "A"])
        XCTAssertEqual(WindowFocusHistory.initialIndex(visible, current: "C", reverse: false), 0)
        XCTAssertEqual(WindowFocusHistory.initialIndex(visible, current: "C", reverse: true), 1)
        history.reconcile(["A", "B", "C"], now: 20)
        XCTAssertEqual(history.recent, ["C", "B", "A"])
        history.reconcile(["A", "C"], now: 51)
        XCTAssertEqual(history.recent, ["C", "A"])
    }

    func testRapidSwitchesUseTemporaryOrderOnly() {
        var history = WindowFocusHistory<String>()
        history.reconcile(["A", "B", "C"])
        history.record("A")
        var pending: String?
        for i in 0..<10 {
            let ids = history.snapshot(visible: ["A", "B", "C"], pending: pending)
            pending = ids[WindowFocusHistory.initialIndex(ids, current: pending ?? history.current, reverse: false)]
            XCTAssertEqual(pending, i.isMultiple(of: 2) ? "B" : "A")
        }
        XCTAssertEqual(history.recent, ["A", "B", "C"])
    }

    func testDelayedFocusFailedSwitchAndMouseOverride() {
        let a = WindowIdentity(pid: 1, element: AXUIElementCreateApplication(1))
        let b1 = WindowIdentity(pid: 2, element: AXUIElementCreateApplication(2))
        let b2 = WindowIdentity(pid: 2, element: AXUIElementCreateApplication(3))
        var confirmed = [WindowIdentity]()
        let coordinator = WindowActivationCoordinator { confirmed.append($0) }
        coordinator.begin(b1, source: a.pid)
        coordinator.observe(a)
        coordinator.observe(b2)
        XCTAssertTrue(confirmed.isEmpty)
        coordinator.observe(b1)
        coordinator.begin(a, source: b1.pid)
        coordinator.observe(b1, finalRead: true)
        XCTAssertNil(coordinator.target)
        coordinator.begin(b1, source: a.pid)
        coordinator.cancel()
        coordinator.observe(b2)
        XCTAssertEqual(confirmed, [b1, b1, b2])
    }
}
