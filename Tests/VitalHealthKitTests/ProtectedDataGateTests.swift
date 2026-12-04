import XCTest
import HealthKit

@_spi(VitalSDKInternals) @testable import VitalCore
@testable import VitalHealthKit

final class ProtectedDataGateTests: XCTestCase {
  func testSyncIsDeferredBeforeFirstUnlock() async {
    let client = VitalHealthKitClient(configuration: .init(value: .init()), store: .debug, storage: .init(storage: .debug))
    client.isProtectedDataAvailable = { false }

    let steps = VitalHealthKitStore.remapResource(.activity)
    await client.sync(steps, [])

    XCTAssertEqual(client.resourcesDeferredUntilUnlock.drain(), [steps])
  }

  func testLocalSyncStateIsNotCreatedBeforeFirstUnlock() async {
    let storage = VitalHealthKitStorage(storage: .debug)
    let client = VitalHealthKitClient(configuration: .init(value: .init()), store: .debug, storage: storage)
    client.isProtectedDataAvailable = { false }

    do {
      _ = try await client.getLocalSyncState()
      XCTFail("Expected ProtectedDataUnavailableError")
    } catch {
      XCTAssertTrue(error is ProtectedDataUnavailableError)
    }

    XCTAssertNil(storage.getLocalSyncState())
  }

  func testResumeDoesNothingBeforeFirstUnlock() {
    let client = VitalHealthKitClient(configuration: .init(value: .init()), store: .debug, storage: .init(storage: .debug))
    client.isProtectedDataAvailable = { false }

    let steps = VitalHealthKitStore.remapResource(.activity)
    client.resourcesDeferredUntilUnlock.insert(steps)
    client.resumeSyncDeferredUntilUnlock()

    XCTAssertEqual(client.resourcesDeferredUntilUnlock.drain(), [steps])
  }
}
