import XCTest

@_spi(VitalSDKInternals) @testable import VitalCore
@testable import VitalHealthKit

final class HealthConfigurationStoreTests: XCTestCase {
  private var directoryURL: URL!
  private var keychain: TestKeychain!
  private var store: HealthConfigurationStore!

  override func setUp() {
    directoryURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("HealthConfigurationStoreTests-\(UUID().uuidString)", isDirectory: true)
    keychain = TestKeychain()
    store = makeStore()
  }

  override func tearDown() {
    try? FileManager.default.removeItem(at: directoryURL)
  }

  func testRoundTrip() throws {
    try store.set(.init(backgroundDeliveryEnabled: true, numberOfDaysToBackFill: 30))

    let configuration = try XCTUnwrap(try store.get())
    XCTAssertTrue(configuration.backgroundDeliveryEnabled)
    XCTAssertEqual(configuration.numberOfDaysToBackFill, 30)
  }

  func testReadableWhileKeychainIsLocked() throws {
    try store.set(.init(numberOfDaysToBackFill: 30))
    keychain.isLocked = true

    let configuration = try XCTUnwrap(try makeStore().get())
    XCTAssertEqual(configuration.numberOfDaysToBackFill, 30)
  }

  func testMigratesLegacyKeychainConfiguration() throws {
    try keychain.storage.set(value: VitalHealthKitClient.Configuration(numberOfDaysToBackFill: 30), key: health_secureStorageKey)

    let configuration = try XCTUnwrap(try store.get())
    XCTAssertEqual(configuration.numberOfDaysToBackFill, 30)

    // Migrated: the Keychain item is gone, and the gist is readable while locked.
    let legacy: VitalHealthKitClient.Configuration? = try keychain.storage.get(key: health_secureStorageKey)
    XCTAssertNil(legacy)

    keychain.isLocked = true
    XCTAssertEqual(try makeStore().get()?.numberOfDaysToBackFill, 30)
  }

  func testUnmigratedConfigurationWhileKeychainIsLockedThrows() throws {
    try keychain.storage.set(value: VitalHealthKitClient.Configuration(), key: health_secureStorageKey)
    keychain.isLocked = true

    XCTAssertThrowsError(try store.get()) { error in
      guard case VitalKeychainError.interactionNotAllowed? = error as? VitalKeychainError else {
        return XCTFail("Expected interactionNotAllowed, got \(error)")
      }
    }
  }

  func testGistTakesPrecedenceOverLegacyKeychain() throws {
    try keychain.storage.set(value: VitalHealthKitClient.Configuration(numberOfDaysToBackFill: 30), key: health_secureStorageKey)
    try store.set(.init(numberOfDaysToBackFill: 60))

    XCTAssertEqual(try store.get()?.numberOfDaysToBackFill, 60)
  }

  func testClearing() throws {
    try store.set(.init())
    try store.set(nil)

    XCTAssertNil(try makeStore().get())
  }

  private func makeStore() -> HealthConfigurationStore {
    HealthConfigurationStore(
      gistStorage: VitalGistStorage(directoryURL: directoryURL),
      secureStorage: keychain.storage
    )
  }
}

private final class TestKeychain: @unchecked Sendable {
  private let lock = NSLock()
  private var items: [String: Data] = [:]
  private var _isLocked = false

  var isLocked: Bool {
    get { lock.withLock { _isLocked } }
    set { lock.withLock { _isLocked = newValue } }
  }

  var storage: VitalSecureStorage {
    VitalSecureStorage(keychain: Keychain(
      set: { [unowned self] data, key in
        try self.lock.withLock {
          if self._isLocked {
            throw VitalKeychainError.interactionNotAllowed
          }
          self.items[key] = data
        }
      },
      get: { [unowned self] key in
        try self.lock.withLock {
          if self._isLocked {
            throw VitalKeychainError.interactionNotAllowed
          }
          return self.items[key]
        }
      },
      clean: { [unowned self] key in
        try self.lock.withLock {
          if self._isLocked {
            throw VitalKeychainError.interactionNotAllowed
          }
          _ = self.items.removeValue(forKey: key)
        }
      }
    ))
  }
}
