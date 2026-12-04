import XCTest

@testable @_spi(VitalSDKInternals) import VitalCore

final class DeferredDefaultsCleanTests: XCTestCase {
  private let suiteName = "io.tryvital.tests.deferred-defaults-clean"
  private var userDefaults: UserDefaults!
  private var gistDirectory: URL!
  private var protectedDataAvailable = ProtectedDataFlag()

  override func setUp() {
    userDefaults = UserDefaults(suiteName: suiteName)!
    userDefaults.removePersistentDomain(forName: suiteName)
    gistDirectory = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    protectedDataAvailable = ProtectedDataFlag()
  }

  override func tearDown() {
    userDefaults.removePersistentDomain(forName: suiteName)
    try? FileManager.default.removeItem(at: gistDirectory)
  }

  func testCleanAfterFirstUnlockIsNotRepeated() {
    let clean = makeClean(gistStorage: VitalGistStorage(directoryURL: gistDirectory))
    protectedDataAvailable.value = true

    clean.clean()
    userDefaults.set(true, forKey: "new-user-state")
    clean.performIfNeeded()

    XCTAssertTrue(userDefaults.bool(forKey: "new-user-state"))
  }

  func testCleanBeforeFirstUnlockIsRepeatedOnceAvailable() {
    let gistStorage = VitalGistStorage(directoryURL: gistDirectory)
    let clean = makeClean(gistStorage: gistStorage)
    protectedDataAvailable.value = false

    clean.clean()
    XCTAssertEqual(gistStorage.get(PendingDefaultsCleanGistKey.self), true)

    // Simulates the clear not persisting before first unlock.
    userDefaults.set(true, forKey: "previous-user-state")

    clean.performIfNeeded()
    XCTAssertTrue(userDefaults.bool(forKey: "previous-user-state"), "Must wait for protected data")

    protectedDataAvailable.value = true
    clean.performIfNeeded()

    XCTAssertFalse(userDefaults.bool(forKey: "previous-user-state"))
    XCTAssertNil(gistStorage.get(PendingDefaultsCleanGistKey.self))
  }

  func testPendingCleanSurvivesRelaunch() {
    protectedDataAvailable.value = false
    makeClean(gistStorage: VitalGistStorage(directoryURL: gistDirectory)).clean()
    userDefaults.set(true, forKey: "previous-user-state")

    // A new process, after first unlock.
    protectedDataAvailable.value = true
    makeClean(gistStorage: VitalGistStorage(directoryURL: gistDirectory)).performIfNeeded()

    XCTAssertFalse(userDefaults.bool(forKey: "previous-user-state"))
  }

  func testRepeatedCleanRunsOncePerProcess() {
    let gistStorage = VitalGistStorage(directoryURL: gistDirectory)
    let clean = makeClean(gistStorage: gistStorage)
    protectedDataAvailable.value = false
    clean.clean()

    protectedDataAvailable.value = true
    clean.performIfNeeded()
    userDefaults.set(true, forKey: "new-user-state")

    // Even if the flag were somehow still set, the new state must not be cleared again.
    try? gistStorage.set(true, for: PendingDefaultsCleanGistKey.self)
    clean.performIfNeeded()

    XCTAssertTrue(userDefaults.bool(forKey: "new-user-state"))
  }

  private func makeClean(gistStorage: VitalGistStorage) -> DeferredDefaultsClean {
    let flag = protectedDataAvailable
    return DeferredDefaultsClean(
      userDefaults: userDefaults,
      suiteName: suiteName,
      gistStorage: gistStorage,
      isProtectedDataAvailable: { flag.value }
    )
  }
}

private final class ProtectedDataFlag: @unchecked Sendable {
  var value = true
}
