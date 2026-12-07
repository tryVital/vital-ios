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

  func testEveryStorageAccessRepeatsPendingClean() {
    let storage = { (clean: DeferredDefaultsClean) in
      VitalBackStorage.userDefaults(self.userDefaults, suiteName: self.suiteName, deferredClean: clean)
    }
    let accesses: [(String, (VitalBackStorage) -> Void)] = [
      ("isConnectedSourceStored", { _ = $0.isConnectedSourceStored("user", .appleHealthKit) }),
      ("storeConnectedSource", { $0.storeConnectedSource("user", .appleHealthKit) }),
      ("flagResource", { $0.flagResource(.activity) }),
      ("isResourceFlagged", { _ = $0.isResourceFlagged(.activity) }),
      ("store", { $0.store(Data(), "key") }),
      ("read", { _ = $0.read("key") }),
      ("storeDouble", { $0.storeDouble(1, "key") }),
      ("readDouble", { _ = $0.readDouble("key") }),
      ("storeDate", { $0.storeDate(Date(), "key") }),
      ("readDate", { _ = $0.readDate("key") }),
      ("remove", { $0.remove("key") }),
      ("dump", { _ = $0.dump() }),
    ]

    for (name, access) in accesses {
      let gistStorage = VitalGistStorage(directoryURL: gistDirectory.appendingPathComponent(name))
      try? gistStorage.set(true, for: PendingDefaultsCleanGistKey.self)
      userDefaults.set(true, forKey: "previous-user-state")

      access(storage(makeClean(gistStorage: gistStorage)))

      XCTAssertFalse(userDefaults.bool(forKey: "previous-user-state"), "\(name) must repeat the pending clean")
    }
  }

  private func makeClean(gistStorage: VitalGistStorage) -> DeferredDefaultsClean {
    let flag = protectedDataAvailable
    return DeferredDefaultsClean(
      userDefaults: userDefaults,
      suiteName: suiteName,
      gistStorage: gistStorage,
      protectedData: ProtectedDataTracker(notificationCenter: NotificationCenter(), probe: { flag.value })
    )
  }
}

private final class ProtectedDataFlag: @unchecked Sendable {
  var value = true
}
