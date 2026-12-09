import XCTest
import HealthKit
import UIKit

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

  func testStatesFollowTheLatestAttempt() {
    let enablement = BackgroundDeliveryEnablement()

    let stepCountAttempt = enablement.beginAttempt(for: stepCount)
    let heartRateAttempt = enablement.beginAttempt(for: heartRate)
    XCTAssertEqual(enablement.states, [stepCount: .enabling, heartRate: .enabling])

    enablement.recordResult(succeeded: true, for: stepCount, attemptID: stepCountAttempt)
    enablement.recordResult(succeeded: false, for: heartRate, attemptID: heartRateAttempt)
    XCTAssertEqual(enablement.states, [stepCount: .enabled, heartRate: .failed])

    let retry = enablement.beginAttempt(for: heartRate)
    enablement.recordResult(succeeded: true, for: heartRate, attemptID: retry)
    XCTAssertEqual(enablement.states, [stepCount: .enabled, heartRate: .enabled])

    enablement.reset()
    XCTAssertEqual(enablement.states, [:])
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
    let client = makeClient(attempts: attempts)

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

  func testErrorIsAFailureEvenIfReportedAsSuccess() {
    var store = VitalHealthKitStore.debug
    store.enableBackgroundDelivery = { _, _, completion in
      completion(true, NSError(domain: "test", code: 1))
    }
    let client = VitalHealthKitClient(configuration: .init(value: .init()), store: store, storage: .init(storage: .debug))

    client.enableBackgroundDelivery(for: [stepCount])
    XCTAssertEqual(client.backgroundDeliveryEnablement.failures, [stepCount])
  }

  func testRetryDoesNothingWhenBackgroundDeliveryIsOff() {
    let attempts = EnablementAttempts(failingOnce: stepCount)
    let client = makeClient(attempts: attempts)

    client.enableBackgroundDelivery(for: [stepCount])
    client.backgroundDeliveryEnabled.set(value: false)

    client.retryFailedBackgroundDeliveryEnablement()
    XCTAssertEqual(attempts.count(for: stepCount), 1)
  }

  func testReconfiguringForgetsFailuresOfPreviousSampleTypes() {
    let attempts = EnablementAttempts(failingOnce: stepCount)
    let client = makeClient(attempts: attempts)

    client.enableBackgroundDelivery(for: [stepCount])
    XCTAssertEqual(client.backgroundDeliveryEnablement.failures, [stepCount])

    // Step count is no longer observed.
    client.enableBackgroundDeliveryAfresh(for: [heartRate])
    XCTAssertEqual(client.backgroundDeliveryEnablement.failures, [])

    client.retryFailedBackgroundDeliveryEnablement()
    XCTAssertEqual(attempts.count(for: stepCount), 1)
  }

  func testSignOutForgetsFailuresBeforeDisablingDelivery() async {
    let attempts = EnablementAttempts(failingOnce: stepCount)
    let failuresWhenDisabling = FailuresSnapshot()
    var store = VitalHealthKitStore.debug
    store.enableBackgroundDelivery = { type, _, completion in
      completion(attempts.attempt(type), nil)
    }
    store.disableBackgroundDelivery = {
      failuresWhenDisabling.capture()
    }

    let client = VitalHealthKitClient(configuration: .init(value: .init()), store: store, storage: .init(storage: .debug))
    client.backgroundDeliveryEnabled.set(value: true)
    failuresWhenDisabling.enablement = client.backgroundDeliveryEnablement

    client.enableBackgroundDelivery(for: [stepCount])
    XCTAssertEqual(client.backgroundDeliveryEnablement.failures, [stepCount])

    await client.resetAutoSync()

    // A retry racing with sign-out finds nothing to re-enable.
    XCTAssertEqual(failuresWhenDisabling.value, [])
    XCTAssertEqual(client.backgroundDeliveryEnablement.failures, [])
  }

  func testProtectedDataBecomingAvailableRetries() {
    let attempts = EnablementAttempts(failingOnce: stepCount)
    let client = makeClient(attempts: attempts)
    let notificationCenter = NotificationCenter()
    client.retryBackgroundDeliveryEnablementOnUnlock(notificationCenter: notificationCenter)

    client.enableBackgroundDelivery(for: [stepCount])
    notificationCenter.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)

    XCTAssertEqual(attempts.count(for: stepCount), 2)
    XCTAssertEqual(client.backgroundDeliveryEnablement.failures, [])
  }

  private func makeClient(attempts: EnablementAttempts) -> VitalHealthKitClient {
    var store = VitalHealthKitStore.debug
    store.enableBackgroundDelivery = { type, _, completion in
      let succeeded = attempts.attempt(type)
      completion(succeeded, nil)
    }

    let client = VitalHealthKitClient(configuration: .init(value: .init()), store: store, storage: .init(storage: .debug))
    client.backgroundDeliveryEnabled.set(value: true)
    return client
  }
}

/// Captures the recorded failures at the moment background delivery is disabled.
private final class FailuresSnapshot: @unchecked Sendable {
  private let lock = NSLock()
  private var _value: Set<HKSampleType>?

  var enablement: BackgroundDeliveryEnablement?

  var value: Set<HKSampleType>? {
    lock.withLock { _value }
  }

  func capture() {
    let failures = enablement?.failures
    lock.withLock { _value = failures }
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
