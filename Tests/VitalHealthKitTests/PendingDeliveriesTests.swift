import XCTest

@testable import VitalHealthKit

/// HealthKit backs off background delivery when completion handlers are not called.
final class PendingDeliveriesTests: XCTestCase {
  func testCompletedPayloadCallsHandlerOnce() throws {
    let pending = PendingDeliveries()
    let calls = Calls()

    let payload = try XCTUnwrap(pending.payload(resources: [], handler: calls.increment))
    payload.completion(.completed)
    payload.completion(.completed)
    pending.close()

    XCTAssertEqual(calls.value, 1)
  }

  func testClosingCallsHandlersOfPayloadsNotCompleted() throws {
    let pending = PendingDeliveries()
    let calls = Calls()

    // Buffered in the listener's stream when the observers were replaced.
    let payload = try XCTUnwrap(pending.payload(resources: [], handler: calls.increment))
    pending.close()
    XCTAssertEqual(calls.value, 1)

    // The cancelled listener may still complete it.
    payload.completion(.completed)
    XCTAssertEqual(calls.value, 1)
  }

  func testCalloutAfterClosingIsCompletedRightAway() {
    let pending = PendingDeliveries()
    let calls = Calls()
    pending.close()

    XCTAssertNil(pending.payload(resources: [], handler: calls.increment))
    XCTAssertEqual(calls.value, 1)
  }
}

private final class Calls: @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0

  var value: Int {
    lock.withLock { count }
  }

  func increment() {
    lock.withLock { count += 1 }
  }
}
