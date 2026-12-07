import XCTest
import UIKit

@testable @_spi(VitalSDKInternals) import VitalCore

final class ProtectedDataTrackerTests: XCTestCase {
  private let available = Flag()
  private let notificationCenter = NotificationCenter()

  private func makeTracker() -> ProtectedDataTracker {
    let available = self.available
    return ProtectedDataTracker(notificationCenter: notificationCenter, probe: { available.value })
  }

  func testHandlerRunsOnceAfterUnlock() {
    let tracker = makeTracker()
    let calls = Counter()
    available.value = false

    XCTAssertFalse(tracker.isAvailable(orOnceAvailable: calls.increment))
    tracker.recheck()
    XCTAssertEqual(calls.value, 0)

    available.value = true
    tracker.recheck()
    tracker.recheck()
    XCTAssertEqual(calls.value, 1)
  }

  func testHandlerIsNotRegisteredWhenAlreadyAvailable() {
    let tracker = makeTracker()
    let calls = Counter()

    XCTAssertTrue(tracker.isAvailable(orOnceAvailable: calls.increment))
    tracker.recheck()

    XCTAssertEqual(calls.value, 0)
  }

  func testUnlockNotificationRunsHandlers() {
    let tracker = makeTracker()
    let calls = Counter()
    available.value = false
    XCTAssertFalse(tracker.isAvailable(orOnceAvailable: calls.increment))

    // Delivered before the data is readable: the handler must stay pending.
    notificationCenter.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
    XCTAssertEqual(calls.value, 0)

    available.value = true
    notificationCenter.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
    XCTAssertEqual(calls.value, 1)
  }

  func testEnteringForegroundCoversMissedUnlockNotification() {
    let tracker = makeTracker()
    let calls = Counter()
    available.value = false
    XCTAssertFalse(tracker.isAvailable(orOnceAvailable: calls.increment))

    available.value = true
    notificationCenter.post(name: UIApplication.willEnterForegroundNotification, object: nil)

    XCTAssertEqual(calls.value, 1)
  }

  func testAvailabilityCheckRunsPendingHandlersOnMainQueue() {
    let tracker = makeTracker()
    let ran = expectation(description: "Pending handler runs")
    available.value = false
    XCTAssertFalse(tracker.isAvailable(orOnceAvailable: {
      XCTAssertTrue(Thread.isMainThread)
      ran.fulfill()
    }))

    available.value = true
    XCTAssertTrue(tracker.isAvailable)

    wait(for: [ran], timeout: 5)
  }
}

private final class Flag: @unchecked Sendable {
  private let lock = NSLock()
  private var _value = true

  var value: Bool {
    get { lock.withLock { _value } }
    set { lock.withLock { _value = newValue } }
  }
}

private final class Counter: @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0

  var value: Int {
    lock.withLock { count }
  }

  func increment() {
    lock.withLock { count += 1 }
  }
}
