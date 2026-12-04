import XCTest

@_spi(VitalSDKInternals) @testable import VitalCore
@testable import VitalHealthKit

final class SignOutCatchUpTests: XCTestCase {
  private var directoryURL: URL!
  private var storage: VitalHealthKitStorage!
  private var configurationStore: HealthConfigurationStore!
  private var catchUp: SignOutCatchUp!

  override func setUpWithError() throws {
    directoryURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("SignOutCatchUpTests-\(UUID().uuidString)", isDirectory: true)
    storage = VitalHealthKitStorage(storage: .debug)
    let gistStorage = VitalGistStorage(directoryURL: directoryURL)
    configurationStore = HealthConfigurationStore(
      gistStorage: gistStorage,
      secureStorage: VitalSecureStorage(keychain: .debug)
    )
    catchUp = SignOutCatchUp(
      storage: storage,
      configurationStore: configurationStore,
      syncProgress: SyncProgressStore(),
      gistStorage: gistStorage
    )
    storage.store(entity: StoredAnchor(key: "anchor", anchor: nil, date: Date(), vitalAnchors: nil))
    try configurationStore.set(.init())
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: directoryURL)
  }

  func testNoSignOutEverDoesNotClean() throws {
    XCTAssertFalse(catchUp.catchUp(coreEpoch: nil))
    XCTAssertFalse(storage.dump().isEmpty)
    XCTAssertNotNil(try configurationStore.get())
  }

  func testMissedSignOutCleansAndRecordsEpoch() throws {
    let epoch = UUID()

    XCTAssertTrue(catchUp.catchUp(coreEpoch: epoch))
    XCTAssertTrue(storage.dump().isEmpty)
    // The Health SDK must not be configured for a signed-out user on the next launch.
    XCTAssertNil(try configurationStore.get())

    // Caught up: the next bind does not clean again.
    storage.store(entity: StoredAnchor(key: "anchor", anchor: nil, date: Date(), vitalAnchors: nil))
    XCTAssertFalse(catchUp.catchUp(coreEpoch: epoch))
    XCTAssertFalse(storage.dump().isEmpty)
  }

  func testSignOutCleanedUpByRegisteredTaskIsNotCleanedAgain() {
    let epoch = UUID()
    catchUp.markCleanedUp(coreEpoch: epoch)

    XCTAssertFalse(catchUp.catchUp(coreEpoch: epoch))
    XCTAssertFalse(storage.dump().isEmpty)
  }

  func testNewerSignOutIsCaughtUp() {
    catchUp.markCleanedUp(coreEpoch: UUID())

    XCTAssertTrue(catchUp.catchUp(coreEpoch: UUID()))
    XCTAssertTrue(storage.dump().isEmpty)
  }
}
