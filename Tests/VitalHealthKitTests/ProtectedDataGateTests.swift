import XCTest
import HealthKit
import Combine

@_spi(VitalSDKInternals) @testable import VitalCore
@testable import VitalHealthKit

final class ProtectedDataGateTests: XCTestCase {
  func testSyncIsDeferredBeforeFirstUnlock() async {
    let client = VitalHealthKitClient(configuration: .init(value: .init()), store: .debug, storage: .init(storage: .debug))
    client.isProtectedDataAvailable = { false }

    let activity = VitalHealthKitStore.remapResource(.activity)
    await client.sync(activity, [])

    XCTAssertEqual(client.resourcesDeferredUntilUnlock.drain(), [activity])
  }

  func testLocalSyncStateIsNotCreatedBeforeFirstUnlock() async {
    let storage = VitalHealthKitStorage(storage: .debug)
    let client = VitalHealthKitClient(configuration: .init(value: .init()), store: .debug, storage: storage)
    client.isProtectedDataAvailable = { false }

    do {
      _ = try await client.getLocalSyncState()
      XCTFail("Expected inaccessible keychain error")
    } catch {
      XCTAssertEqual(error as? VitalJWTAuthError, .keychainInaccessible)
    }

    XCTAssertNil(storage.getLocalSyncState())
  }

  func testResumeDoesNothingBeforeFirstUnlock() {
    let client = VitalHealthKitClient(configuration: .init(value: .init()), store: .debug, storage: .init(storage: .debug))
    client.isProtectedDataAvailable = { false }

    let activity = VitalHealthKitStore.remapResource(.activity)
    client.resourcesDeferredUntilUnlock.insert(activity)
    client.resumeSyncDeferredUntilUnlock()

    XCTAssertEqual(client.resourcesDeferredUntilUnlock.drain(), [activity])
  }

  func testSignOutForgetsDeferredSyncs() async {
    let client = VitalHealthKitClient(configuration: .init(value: .init()), store: .debug, storage: .init(storage: .debug))
    client.resourcesDeferredUntilUnlock.insert(VitalHealthKitStore.remapResource(.activity))

    await client.resetAutoSync()

    XCTAssertEqual(client.resourcesDeferredUntilUnlock.drain(), [])
  }

  func testResumeDoesNothingWhenSignedOut() {
    let client = VitalHealthKitClient(configuration: .init(value: .init()), store: .debug, storage: .init(storage: .debug))
    client.isProtectedDataAvailable = { true }
    XCTAssertFalse(VitalClient.status.contains(.signedIn))

    let activity = VitalHealthKitStore.remapResource(.activity)
    client.resourcesDeferredUntilUnlock.insert(activity)
    client.resumeSyncDeferredUntilUnlock()

    XCTAssertEqual(client.resourcesDeferredUntilUnlock.drain(), [activity])
  }

  func testConnectionStatusIsPublishedAgainOnceAfterUnlock() {
    let client = VitalHealthKitClient(configuration: .init(value: .init()), store: .debug, storage: .init(storage: .debug))
    let emissions = EmissionCount()
    let cancellable = client.connectionStatusPublisher().sink { _ in emissions.increment() }
    defer { cancellable.cancel() }
    XCTAssertEqual(emissions.value, 1)

    client.isProtectedDataAvailable = { false }
    client.resumeSyncDeferredUntilUnlock()
    XCTAssertEqual(emissions.value, 1)

    client.isProtectedDataAvailable = { true }
    client.resumeSyncDeferredUntilUnlock()
    client.resumeSyncDeferredUntilUnlock()
    XCTAssertEqual(emissions.value, 2)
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
    client.isProtectedDataAvailable = { false }

    do {
      try await client.disconnect()
      XCTFail("Expected inaccessible keychain error")
    } catch {
      XCTAssertEqual(error as? VitalJWTAuthError, .keychainInaccessible)
    }

    XCTAssertEqual(deregistrations.value, 0)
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
