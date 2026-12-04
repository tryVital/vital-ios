import Foundation
@_spi(VitalSDKInternals) import VitalCore

/// Persists the Health SDK configuration.
///
/// The configuration has no secrets. It is stored in Gist Storage, which is readable before the
/// first device unlock. This guarantees that `automaticConfiguration()` can set up the HealthKit
/// observer queries during app launch, as HealthKit requires, even when the app is launched in the
/// background before first unlock.
///
/// Earlier SDK versions stored the configuration in the Keychain. It is migrated on first read.
struct HealthConfigurationStore {
  let gistStorage: VitalGistStorage
  let secureStorage: VitalSecureStorage

  init(
    gistStorage: VitalGistStorage = .shared,
    secureStorage: VitalSecureStorage = .init(keychain: .live)
  ) {
    self.gistStorage = gistStorage
    self.secureStorage = secureStorage
  }

  /// - throws: `VitalKeychainError.interactionNotAllowed` if the configuration has not been
  ///   migrated yet, and the Keychain is inaccessible.
  func get() throws -> VitalHealthKitClient.Configuration? {
    if let configuration = gistStorage.get(HealthConfigurationGistKey.self) {
      return configuration
    }

    return try migrateFromKeychain()
  }

  func set(_ configuration: VitalHealthKitClient.Configuration?) throws {
    try gistStorage.set(configuration, for: HealthConfigurationGistKey.self)
  }

  private func migrateFromKeychain() throws -> VitalHealthKitClient.Configuration? {
    let legacyConfiguration: VitalHealthKitClient.Configuration? = try secureStorage.get(key: health_secureStorageKey)

    guard let legacyConfiguration else {
      return nil
    }

    try set(legacyConfiguration)
    secureStorage.clean(key: health_secureStorageKey)

    VitalLogger.healthKit.info("migrated configuration from Keychain", source: "Configuration")
    return legacyConfiguration
  }
}

enum HealthConfigurationGistKey: GistKey {
  typealias T = VitalHealthKitClient.Configuration
  static var identifier: String { "vital_healthkit_configuration" }
}
