import XCTest
import UIKit

@_spi(VitalSDKInternals) @testable import VitalCore
@testable import VitalHealthKit

final class UnlockRetryTests: XCTestCase {
  private var notificationCenter: NotificationCenter!
  private var retry: UnlockRetry!

  override func setUp() {
    notificationCenter = NotificationCenter()
    retry = UnlockRetry(notificationCenter: notificationCenter)
  }

  override func tearDown() {
    retry.cancel()
  }

  func testRetriesWhenProtectedDataBecomesAvailable() {
    let device = LockableDevice()

    retry.schedule {
      try device.attempt()
    }
    XCTAssertEqual(device.successes, 0)
    XCTAssertTrue(retry.isPending)

    device.unlock()
    postUnlock()

    XCTAssertEqual(device.successes, 1)
    XCTAssertFalse(retry.isPending)

    // Later unlocks do not run the work again.
    postUnlock()
    XCTAssertEqual(device.successes, 1)
  }

  func testUnlockBeforeRegistrationIsNotMissed() {
    let device = LockableDevice()
    device.unlock()

    // The first attempt failed while locked, but the device unlocked before scheduling.
    retry.schedule {
      try device.attempt()
    }

    XCTAssertEqual(device.successes, 1)
    XCTAssertFalse(retry.isPending)
  }

  func testStillLockedOnNotificationKeepsWaiting() {
    let device = LockableDevice()

    retry.schedule {
      try device.attempt()
    }
    postUnlock()

    XCTAssertEqual(device.successes, 0)
    XCTAssertTrue(retry.isPending)

    device.unlock()
    postUnlock()
    XCTAssertEqual(device.successes, 1)
  }

  func testOtherErrorStopsRetrying() {
    let attempts = AttemptCount()

    retry.schedule {
      attempts.increment()
      throw URLError(.unknown)
    }

    XCTAssertFalse(retry.isPending)
    postUnlock()
    XCTAssertEqual(attempts.value, 1)
  }

  func testSchedulingAgainReplacesPendingRetry() {
    let device = LockableDevice()
    let firstWork = AttemptCount()
    let secondWork = AttemptCount()

    retry.schedule {
      firstWork.increment()
      try device.attempt()
    }
    retry.schedule {
      secondWork.increment()
      try device.attempt()
    }

    device.unlock()
    postUnlock()

    // The first work only ran its immediate retry; the unlock runs the second work only.
    XCTAssertEqual(firstWork.value, 1)
    XCTAssertEqual(secondWork.value, 2)
  }

  private func postUnlock() {
    notificationCenter.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
  }
}

private final class LockableDevice: @unchecked Sendable {
  private let lock = NSLock()
  private var isLocked = true
  private var _successes = 0

  var successes: Int {
    lock.withLock { _successes }
  }

  func unlock() {
    lock.withLock { isLocked = false }
  }

  func attempt() throws {
    try lock.withLock {
      if isLocked {
        throw VitalKeychainError.interactionNotAllowed
      }
      _successes += 1
    }
  }
}

private final class AttemptCount: @unchecked Sendable {
  private let lock = NSLock()
  private var _value = 0

  var value: Int {
    lock.withLock { _value }
  }

  func increment() {
    lock.withLock { _value += 1 }
  }
}
