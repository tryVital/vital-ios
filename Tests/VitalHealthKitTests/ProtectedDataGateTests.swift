import XCTest
import HealthKit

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
}
