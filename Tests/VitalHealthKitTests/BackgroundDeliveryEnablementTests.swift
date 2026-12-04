import XCTest
import HealthKit

@_spi(VitalSDKInternals) @testable import VitalCore
@testable import VitalHealthKit

final class BackgroundDeliveryEnablementTests: XCTestCase {
  private let stepCount = HKQuantityType.quantityType(forIdentifier: .stepCount)!
  private let heartRate = HKQuantityType.quantityType(forIdentifier: .heartRate)!

  func testFailureIsRecordedUntilALaterAttemptSucceeds() {
    let enablement = BackgroundDeliveryEnablement()

    let firstAttempt = enablement.beginAttempt(for: stepCount)
    enablement.recordResult(succeeded: false, for: stepCount, attemptID: firstAttempt)
    XCTAssertEqual(enablement.failures, [stepCount])

    let retry = enablement.beginAttempt(for: stepCount)
    enablement.recordResult(succeeded: true, for: stepCount, attemptID: retry)
    XCTAssertEqual(enablement.failures, [])
  }

  func testStaleResultIsIgnored() {
    let enablement = BackgroundDeliveryEnablement()

    let firstAttempt = enablement.beginAttempt(for: stepCount)
    let retry = enablement.beginAttempt(for: stepCount)

    enablement.recordResult(succeeded: true, for: stepCount, attemptID: retry)
    // The superseded attempt fails late; it must not mark the sample type as failed.
    enablement.recordResult(succeeded: false, for: stepCount, attemptID: firstAttempt)
    XCTAssertEqual(enablement.failures, [])
  }

  func testResultFromBeforeResetIsIgnored() {
    let enablement = BackgroundDeliveryEnablement()

    let attempt = enablement.beginAttempt(for: heartRate)
    enablement.reset()
    enablement.recordResult(succeeded: false, for: heartRate, attemptID: attempt)
    XCTAssertEqual(enablement.failures, [])
  }

  func testClientRetriesOnlyFailedSampleTypes() {
    let attempts = EnablementAttempts(failingOnce: stepCount)
    var store = VitalHealthKitStore.debug
    store.enableBackgroundDelivery = { type, _, completion in
      let succeeded = attempts.attempt(type)
      completion(succeeded, nil)
    }
    let client = VitalHealthKitClient(configuration: .init(value: .init()), store: store, storage: .init(storage: .debug))

    client.enableBackgroundDelivery(for: [stepCount, heartRate])
    XCTAssertEqual(client.backgroundDeliveryEnablement.failures, [stepCount])

    client.retryFailedBackgroundDeliveryEnablement()
    XCTAssertEqual(client.backgroundDeliveryEnablement.failures, [])
    XCTAssertEqual(attempts.count(for: stepCount), 2)
    XCTAssertEqual(attempts.count(for: heartRate), 1)

    // Nothing left to retry.
    client.retryFailedBackgroundDeliveryEnablement()
    XCTAssertEqual(attempts.count(for: stepCount), 2)
  }
}

private final class EnablementAttempts: @unchecked Sendable {
  private let lock = NSLock()
  private let failingOnce: HKObjectType
  private var counts: [HKObjectType: Int] = [:]

  init(failingOnce: HKObjectType) {
    self.failingOnce = failingOnce
  }

  func attempt(_ type: HKObjectType) -> Bool {
    lock.withLock {
      let count = counts[type, default: 0] + 1
      counts[type] = count

      let shouldFail = type == failingOnce && count == 1
      return !shouldFail
    }
  }

  func count(for type: HKObjectType) -> Int {
    lock.withLock { counts[type, default: 0] }
  }
}
