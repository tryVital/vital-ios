import XCTest
import HealthKit
import Combine

@_spi(VitalSDKInternals) @testable import VitalCore
@testable import VitalHealthKit

final class ProtectedDataGateTests: XCTestCase {
  private let available = AvailabilityFlag()

  private func makeTracker() -> ProtectedDataTracker {
    let available = self.available
    return ProtectedDataTracker(notificationCenter: NotificationCenter(), probe: { available.value })
  }

  func testSyncIsDeferredBeforeFirstUnlock() async {
    SyncProgressStore.shared.clear()
    defer { SyncProgressStore.shared.clear() }

    let client = VitalHealthKitClient(configuration: .init(value: .init()), store: .debug, storage: .init(storage: .debug))
    client.protectedData = makeTracker()
    available.value = false

    let activity = VitalHealthKitStore.remapResource(.activity)
    await client.sync(activity, [])

    XCTAssertEqual(client.resourcesDeferredUntilUnlock.drain(), [activity])

    // Recorded, so that the reported sync progress shows why no sync followed the callout.
    let events = SyncProgressStore.shared.get().backfillTypes[.activity]?.systemEvents ?? []
    XCTAssertEqual(events.map(\.type), [.syncDeferredUntilFirstUnlock])
  }

  func testLocalSyncStateIsNotCreatedBeforeFirstUnlock() async {
    let storage = VitalHealthKitStorage(storage: .debug)
    let client = VitalHealthKitClient(configuration: .init(value: .init()), store: .debug, storage: storage)
    client.protectedData = makeTracker()
    available.value = false

    do {
      _ = try await client.getLocalSyncState()
      XCTFail("Expected inaccessible keychain error")
    } catch {
      XCTAssertEqual(error as? VitalJWTAuthError, .keychainInaccessible)
    }

    XCTAssertNil(storage.getLocalSyncState())
  }

  func testDeferredSyncsWaitForFirstUnlock() async {
    let client = VitalHealthKitClient(configuration: .init(value: .init()), store: .debug, storage: .init(storage: .debug))
    let tracker = makeTracker()
    client.protectedData = tracker
    available.value = false

    let activity = VitalHealthKitStore.remapResource(.activity)
    await client.sync(activity, [])
    tracker.recheck()

    XCTAssertEqual(client.resourcesDeferredUntilUnlock.drain(), [activity])
  }

  func testDeferredSyncsRunAfterFirstUnlock() async {
    let client = VitalHealthKitClient(configuration: .init(value: .init()), store: .debug, storage: .init(storage: .debug))
    let tracker = makeTracker()
    client.protectedData = tracker
    client.isCoreSignedIn = { true }
    available.value = false

    let activity = VitalHealthKitStore.remapResource(.activity)
    await client.sync(activity, [])
    available.value = true
    tracker.recheck()

    XCTAssertEqual(client.resourcesDeferredUntilUnlock.drain(), [])
  }

  func testSyncRacingFirstUnlockRunsDeferredSyncs() async {
    let client = VitalHealthKitClient(configuration: .init(value: .init()), store: .debug, storage: .init(storage: .debug))
    // Unavailable for the gate, available by the time the deferred sync is registered.
    let probes = EmissionCount()
    client.protectedData = ProtectedDataTracker(notificationCenter: NotificationCenter(), probe: {
      probes.increment()
      return probes.value > 1
    })
    client.isCoreSignedIn = { true }

    let activity = VitalHealthKitStore.remapResource(.activity)
    await client.sync(activity, [])

    XCTAssertEqual(client.resourcesDeferredUntilUnlock.drain(), [])
  }

  func testSignOutForgetsDeferredSyncs() async {
    let client = VitalHealthKitClient(configuration: .init(value: .init()), store: .debug, storage: .init(storage: .debug))
    client.resourcesDeferredUntilUnlock.insert(VitalHealthKitStore.remapResource(.activity))

    await client.resetAutoSync()

    XCTAssertEqual(client.resourcesDeferredUntilUnlock.drain(), [])
  }

  func testDeferredSyncsAreKeptWhenSignedOutAtUnlock() async {
    let client = VitalHealthKitClient(configuration: .init(value: .init()), store: .debug, storage: .init(storage: .debug))
    let tracker = makeTracker()
    client.protectedData = tracker
    available.value = false
    XCTAssertFalse(VitalClient.status.contains(.signedIn))

    let activity = VitalHealthKitStore.remapResource(.activity)
    await client.sync(activity, [])
    available.value = true
    tracker.recheck()

    XCTAssertEqual(client.resourcesDeferredUntilUnlock.drain(), [activity])
  }

  func testConnectionStatusIsPublishedAgainOnceAfterUnlock() {
    let client = VitalHealthKitClient(configuration: .init(value: .init()), store: .debug, storage: .init(storage: .debug))
    let tracker = makeTracker()
    client.protectedData = tracker
    let emissions = EmissionCount()
    let cancellable = client.connectionStatusPublisher().sink { _ in emissions.increment() }
    defer { cancellable.cancel() }
    XCTAssertEqual(emissions.value, 1)

    available.value = false
    client.resumeSyncOnUnlock()
    tracker.recheck()
    XCTAssertEqual(emissions.value, 1)

    available.value = true
    tracker.recheck()
    tracker.recheck()
    XCTAssertEqual(emissions.value, 2)
  }

  func testConnectionStatusIsNotPublishedAgainWhenAvailableAtLaunch() {
    let client = VitalHealthKitClient(configuration: .init(value: .init()), store: .debug, storage: .init(storage: .debug))
    let tracker = makeTracker()
    client.protectedData = tracker
    let emissions = EmissionCount()
    let cancellable = client.connectionStatusPublisher().sink { _ in emissions.increment() }
    defer { cancellable.cancel() }

    client.resumeSyncOnUnlock()
    tracker.recheck()

    XCTAssertEqual(emissions.value, 1)
  }
}

extension ProtectedDataGateTests {
  func testDisconnectBeforeFirstUnlockFailsBeforeDeregistering() async {
    let deregistrations = EmissionCount()
    var vitalClient = VitalClientProtocol.debug
    vitalClient.deregisterProvider = { _ in deregistrations.increment() }

    let client = VitalHealthKitClient(
      configuration: .init(value: .init(connectionPolicy: .explicit)),
      store: .debug,
      storage: .init(storage: .debug),
      vitalClient: vitalClient
    )
    client.protectedData = makeTracker()
    available.value = false

    do {
      try await client.disconnect()
      XCTFail("Expected inaccessible keychain error")
    } catch {
      XCTAssertEqual(error as? VitalJWTAuthError, .keychainInaccessible)
    }

    XCTAssertEqual(deregistrations.value, 0)
  }
}

private final class AvailabilityFlag: @unchecked Sendable {
  private let lock = NSLock()
  private var _value = true

  var value: Bool {
    get { lock.withLock { _value } }
    set { lock.withLock { _value = newValue } }
  }
}

private final class EmissionCount: @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0

  var value: Int {
    lock.withLock { count }
  }

  func increment() {
    lock.withLock { count += 1 }
  }
}
