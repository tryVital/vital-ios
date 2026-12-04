import Foundation

internal let legacyRestorationStateKey: String = "core_secureStorageKey"
internal let legacyUserIdKey: String = "user_secureStorageKey"

struct VitalClientRestorationState: Equatable, Codable {
  let configuration: VitalClient.Configuration
  let apiVersion: String

  // Backward compatibility with Legacy API Key mode
  let apiKey: String?
  let environment: Environment?

  // Nullable for compatibility
  let strategy: ConfigurationStrategy?

  func resolveStrategy() throws -> ConfigurationStrategy {
    if let strategy = strategy {
      return strategy
    }

    if let apiKey = apiKey, let environment = environment {
      return .apiKey(apiKey, environment)
    }

    throw DecodingError.dataCorrupted(
      .init(codingPath: [], debugDescription: "persisted SDK configuration seems corrupted")
    )
  }
}

extension VitalClient {

  static func migrateSecretsIfNeeded() throws {
    // Migration requires readable credentials. A locked Keychain defers migration until unlock.
    if let jwtSession = try sharedNoAutoConfig.jwtAuth.resolveRecordForMigration() {
      // Signed in as JWT User.
      try Current.startupParamsStorage.set(
        SDKStartupParams(
          userId: UUID(uuidString: jwtSession.userId)!,
          authStrategy: .jwt(jwtSession.environment)
        )
      )
      // Startup params are now the install-scoped state. The legacy gist is no longer needed.
      try? Current.legacyJWTGistStorage.set(nil)

      VitalLogger.core.info("migrated from JWT Keychain record", source: "StartupParamsMigration")
      return
    }

    if Current.legacyJWTGistStorage.get() != nil {
      try? Current.legacyJWTGistStorage.set(nil)
    }

    // Check for VitalClientRestorationState
    let secureStorage = Current.secureStorage

    let restorationState: VitalClientRestorationState? = try secureStorage.get(key: legacyRestorationStateKey)

    if
      let state = restorationState,
      case let .apiKey(apiKey, environment) = try state.resolveStrategy(),
      let rawUserId: String = try secureStorage.get(key: legacyUserIdKey),
      let userId = UUID(uuidString: rawUserId)
    {
      try Current.startupParamsStorage.set(
        SDKStartupParams(userId: userId, authStrategy: .apiKey(apiKey, environment))
      )

      VitalLogger.core.info("migrated from API Key and User ID keychain items", source: "StartupParamsMigration")
      secureStorage.clean(key: legacyUserIdKey)
      secureStorage.clean(key: legacyRestorationStateKey)
    }
  }
}

/// The non-secret JWT gist written by SDK versions before startup params existed.
///
/// Like startup params, it lives in Gist Storage, which app uninstallation clears while the Keychain
/// item survives. Migration reads it only to tell an upgrade apart from a reinstall, then deletes it.
internal struct LegacyJWTAuthRecordGist: Codable {
  let environment: Environment
  let userId: String
  let teamId: String

  func matches(_ snapshot: VitalJWTAuthSessionSnapshot) -> Bool {
    environment == snapshot.environment && userId == snapshot.userId && teamId == snapshot.teamId
  }
}

internal struct LegacyJWTGistStorage {
  init() {}

  var get: () -> LegacyJWTAuthRecordGist? = {
    VitalGistStorage.shared.get(LegacyJWTAuthRecordGistKey.self)
  }

  var set: (_ newValue: LegacyJWTAuthRecordGist?) throws -> Void = { newValue in
    try VitalGistStorage.shared.set(newValue, for: LegacyJWTAuthRecordGistKey.self)
  }
}

enum LegacyJWTAuthRecordGistKey: GistKey {
  typealias T = LegacyJWTAuthRecordGist
  static var identifier: String { "vital_jwt_auth_gist" }
}
