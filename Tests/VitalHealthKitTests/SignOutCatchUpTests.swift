import XCTest

@_spi(VitalSDKInternals) @testable import VitalCore
@testable import VitalHealthKit

final class SignOutCatchUpTests: XCTestCase {
  private var directoryURL: URL!
  private var storage: VitalHealthKitStorage!
  private var catchUp: SignOutCatchUp!

  override func setUpWithError() throws {
    directoryURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("SignOutCatchUpTests-\(UUID().uuidString)", isDirectory: true)
    storage = VitalHealthKitStorage(storage: .debug)
    catchUp = SignOutCatchUp(
      storage: storage,
      syncProgress: SyncProgressStore(),
      gistStorage: VitalGistStorage(directoryURL: directoryURL)
    )
    storage.store(entity: StoredAnchor(key: "anchor", anchor: nil, date: Date(), vitalAnchors: nil))
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: directoryURL)
  }

  func testNoSignOutEverDoesNotClean() {
    XCTAssertFalse(catchUp.catchUp(coreEpoch: nil))
    XCTAssertFalse(storage.dump().isEmpty)
  }

  func testMissedSignOutCleansAndRecordsEpoch() {
    let epoch = UUID()

    XCTAssertTrue(catchUp.catchUp(coreEpoch: epoch))
    XCTAssertTrue(storage.dump().isEmpty)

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
