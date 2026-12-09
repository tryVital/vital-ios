import XCTest
import HealthKit
import UIKit

@_spi(VitalSDKInternals) @testable import VitalCore
@testable import VitalHealthKit

final class BackgroundDeliveryEnablementTests: XCTestCase {
  private let stepCount = HKQuantityType.quantityType(forIdentifier: .stepCount)!
  private let heartRate = HKQuantityType.quantityType(forIdentifier: .heartRate)!
  private let glucose = HKQuantityType.quantityType(forIdentifier: .bloodGlucose)!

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

  func testRetainForgetsOnlySampleTypesNoLongerObserved() {
    let enablement = BackgroundDeliveryEnablement()

    let stepCountAttempt = enablement.beginAttempt(for: stepCount)
    let heartRateAttempt = enablement.beginAttempt(for: heartRate)
    enablement.recordResult(succeeded: true, for: stepCount, attemptID: stepCountAttempt)

    enablement.retain(only: [stepCount])
    XCTAssertEqual(enablement.states, [stepCount: .enabled])

    // The attempt for the sample type no longer observed is stale.
    enablement.recordResult(succeeded: false, for: heartRate, attemptID: heartRateAttempt)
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

  // Retries go through the background delivery refresh, which registers each type at its
  // configured frequency, so these tests drive it through `checkBackgroundUpdates`.

  func testClientRetriesOnlyFailedSampleTypes() async throws {
    let attempts = EnablementAttempts(failingOnce: glucose)
    let client = try await makeConfiguredClient(attempts: attempts)
    await waitUntil { client.backgroundDeliveryEnablement.failures == [self.glucose] }

    client.retryFailedBackgroundDeliveryEnablement()
    await waitUntil { attempts.count(for: self.glucose) == 2 && client.backgroundDeliveryEnablement.failures.isEmpty }
    XCTAssertEqual(client.backgroundDeliveryEnablement.failures, [])
    XCTAssertEqual(attempts.count(for: glucose), 2)
    XCTAssertEqual(attempts.count(for: heartRate), 1)

    // Nothing left to retry.
    client.retryFailedBackgroundDeliveryEnablement()
    try await Task.sleep(nanoseconds: 300_000_000)
    XCTAssertEqual(attempts.count(for: glucose), 2)
  }

  func testErrorIsAFailureEvenIfReportedAsSuccess() async throws {
    var store = makeStore(authorized: AuthorizedTypes([heartRate, glucose]))
    store.enableBackgroundDelivery = { _, _, completion in
      completion(true, NSError(domain: "test", code: 1))
    }
    let client = try await makeConfiguredClient(store: store)

    await waitUntil { client.backgroundDeliveryEnablement.failures.count == 2 }
    XCTAssertEqual(client.backgroundDeliveryEnablement.failures, [heartRate, glucose])
  }

  func testRetryDoesNothingWhenBackgroundDeliveryIsOff() async throws {
    let attempts = EnablementAttempts(failingOnce: glucose)
    let client = try await makeConfiguredClient(attempts: attempts)
    await waitUntil { client.backgroundDeliveryEnablement.failures == [self.glucose] }
    client.backgroundDeliveryEnabled.set(value: false)

    client.retryFailedBackgroundDeliveryEnablement()
    try await Task.sleep(nanoseconds: 300_000_000)
    XCTAssertEqual(attempts.count(for: glucose), 1)
  }

  func testReconfiguringForgetsFailuresOfPreviousSampleTypes() async throws {
    let attempts = EnablementAttempts(failingOnce: glucose)
    let authorized = AuthorizedTypes([heartRate, glucose])
    let client = try await makeConfiguredClient(attempts: attempts, authorized: authorized)
    await waitUntil { client.backgroundDeliveryEnablement.failures == [self.glucose] }

    // Glucose is no longer observed.
    authorized.set([heartRate])
    try await client.checkBackgroundUpdates(isBackgroundEnabled: true)
    XCTAssertEqual(client.backgroundDeliveryEnablement.failures, [])

    client.retryFailedBackgroundDeliveryEnablement()
    try await Task.sleep(nanoseconds: 300_000_000)
    XCTAssertEqual(attempts.count(for: glucose), 1)
  }

  func testObservingMoreTypesKeepsStatesOfTypesStillObserved() async throws {
    let attempts = EnablementAttempts(failingOnce: stepCount)
    let authorized = AuthorizedTypes([heartRate])
    let client = try await makeConfiguredClient(attempts: attempts, authorized: authorized)
    await waitUntil { client.backgroundDeliveryEnablement.states == [self.heartRate: .enabled] }

    // Heart rate is still registered from earlier in this run, so it is not registered again.
    authorized.set([heartRate, glucose])
    try await client.checkBackgroundUpdates(isBackgroundEnabled: true)
    await waitUntil { client.backgroundDeliveryEnablement.states[self.glucose] == .enabled }

    XCTAssertEqual(client.backgroundDeliveryEnablement.states, [heartRate: .enabled, glucose: .enabled])
    XCTAssertEqual(attempts.count(for: heartRate), 1)
  }

  func testSignOutForgetsFailuresBeforeDisablingDelivery() async throws {
    let attempts = EnablementAttempts(failingOnce: glucose)
    let failuresWhenDisabling = FailuresSnapshot()
    var store = makeStore(authorized: AuthorizedTypes([heartRate, glucose]))
    store.enableBackgroundDelivery = { type, _, completion in
      completion(attempts.attempt(type), nil)
    }
    store.disableAllBackgroundDelivery = {
      failuresWhenDisabling.capture()
    }

    let client = try await makeConfiguredClient(store: store)
    failuresWhenDisabling.enablement = client.backgroundDeliveryEnablement
    await waitUntil { client.backgroundDeliveryEnablement.failures == [self.glucose] }

    await client.resetAutoSync()

    // A retry racing with sign-out finds nothing to re-enable.
    XCTAssertEqual(failuresWhenDisabling.value, [])
    XCTAssertEqual(client.backgroundDeliveryEnablement.failures, [])
  }

  func testProtectedDataBecomingAvailableRetries() async throws {
    let attempts = EnablementAttempts(failingOnce: glucose)
    let client = try await makeConfiguredClient(attempts: attempts)
    let notificationCenter = NotificationCenter()
    client.retryBackgroundDeliveryEnablementOnUnlock(notificationCenter: notificationCenter)
    await waitUntil { client.backgroundDeliveryEnablement.failures == [self.glucose] }

    notificationCenter.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)

    await waitUntil { attempts.count(for: self.glucose) == 2 && client.backgroundDeliveryEnablement.failures.isEmpty }
    XCTAssertEqual(attempts.count(for: glucose), 2)
    XCTAssertEqual(client.backgroundDeliveryEnablement.failures, [])
  }

  private func makeStore(authorized: AuthorizedTypes) -> VitalHealthKitStore {
    var store = VitalHealthKitStore.debug
    store.authorizationState = { _ in
      let types = authorized.value
      var resources: [VitalResource: Bool] = [:]
      if types.contains(self.heartRate) { resources[.vitals(.heartRate)] = true }
      if types.contains(self.glucose) { resources[.vitals(.glucose)] = true }
      let statuses = Dictionary(uniqueKeysWithValues: types.map { ($0 as HKObjectType, HKAuthorizationStatus.sharingAuthorized) })
      return (resources, statuses, Set(types))
    }
    return store
  }

  private func makeConfiguredClient(
    attempts: EnablementAttempts,
    authorized: AuthorizedTypes? = nil
  ) async throws -> VitalHealthKitClient {
    var store = makeStore(authorized: authorized ?? AuthorizedTypes([heartRate, glucose]))
    store.enableBackgroundDelivery = { type, _, completion in
      completion(attempts.attempt(type), nil)
    }
    return try await makeConfiguredClient(store: store)
  }

  private func makeConfiguredClient(store: VitalHealthKitStore) async throws -> VitalHealthKitClient {
    let storage = VitalHealthKitStorage(storage: .debug)
    let params = UserSDKHealthKitParams(
      queryChunkSizesBackground: .init(
        timeseries: 2500, electrocardiogram: 1, workout: 1, sleep: 0, activityTimeseries: 2500
      ),
      queryChunkSizesForeground: .init(
        timeseries: 10000, electrocardiogram: 4, workout: 5, sleep: 0, activityTimeseries: 10000
      ),
      workoutStream: true,
      workoutHeartRate: true
    )
    try storage.setLocalSyncState(LocalSyncState(
      status: .active, historicalStageAnchor: Date(), defaultDaysToBackfill: 90,
      teamDataPullPreferences: nil, ingestionStart: .distantPast, ingestionEnd: nil,
      perDeviceActivityTS: false, expiresAt: .distantFuture, reportingInterval: nil,
      params: params
    ))

    let client = VitalHealthKitClient(
      configuration: .init(value: .init(backgroundDeliveryEnabled: true, connectionPolicy: .explicit)),
      store: store, storage: storage, vitalClient: .debug
    )
    client.backgroundDeliveryEnabled.set(value: true)
    try await client.checkBackgroundUpdates(isBackgroundEnabled: true)
    return client
  }

  private func waitUntil(_ condition: @escaping () -> Bool) async {
    let deadline = Date().addingTimeInterval(5)
    while !condition() && Date() < deadline {
      try? await Task.sleep(nanoseconds: 10_000_000)
    }
  }
}

private final class AuthorizedTypes: @unchecked Sendable {
  private let lock = NSLock()
  private var types: [HKSampleType]

  init(_ types: [HKSampleType]) {
    self.types = types
  }

  var value: [HKSampleType] {
    lock.withLock { types }
  }

  func set(_ types: [HKSampleType]) {
    lock.withLock { self.types = types }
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
