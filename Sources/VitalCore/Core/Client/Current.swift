internal enum Current {
  static var secureStorage = VitalSecureStorage(keychain: .live)
  static var startupParamsStorage = SDKStartupParamsStorage()
  static var legacyJWTGistStorage = LegacyJWTGistStorage()
  static var signOutEpochStorage = SignOutEpochStorage()

  /// Keychain items are `accessibleAfterFirstUnlock`, so they become accessible together with
  /// the data that the probe checks.
  static var isProtectedDataAvailable: () -> Bool = { VitalProtectedData.isAvailableAfterFirstUnlock }
}
