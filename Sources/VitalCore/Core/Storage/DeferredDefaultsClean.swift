import Foundation

/// Clears a UserDefaults suite, even before first unlock.
///
/// Before first unlock, UserDefaults reads empty, and clearing it may not persist. Sign-out
/// would then leave the previous user's sync state behind. So a clear before first unlock is
/// also recorded in Gist Storage, which is readable before first unlock. It is repeated before
/// the first access to the suite once protected data is available.
///
/// Every access to the suite must call `performIfNeeded()` first, so that nothing can read or
/// write the suite between first unlock and the repeated clear.
internal final class DeferredDefaultsClean: @unchecked Sendable {
  private let userDefaults: UserDefaults
  private let suiteName: String
  private let gistStorage: VitalGistStorage
  private let isProtectedDataAvailable: () -> Bool
  private let lock = NSLock()

  /// At most one repeated clear per process, even if the pending flag cannot be cleared.
  private var performed = false

  init(
    userDefaults: UserDefaults,
    suiteName: String,
    gistStorage: VitalGistStorage = .shared,
    isProtectedDataAvailable: @escaping () -> Bool = { VitalProtectedData.isAvailableAfterFirstUnlock }
  ) {
    self.userDefaults = userDefaults
    self.suiteName = suiteName
    self.gistStorage = gistStorage
    self.isProtectedDataAvailable = isProtectedDataAvailable
  }

  func clean() {
    lock.withLock {
      // Checked before clearing: if the device unlocks during the clear, the clear may still not
      // have persisted.
      let wasAvailable = isProtectedDataAvailable()

      if !wasAvailable {
        // Recorded before clearing, so that an access racing the unlock repeats the clear.
        do {
          try gistStorage.set(true, for: PendingDefaultsCleanGistKey.self)
          VitalLogger.core.info("deferred until first unlock", source: "DefaultsClean")
        } catch let error {
          VitalLogger.core.error("failed to record pending clean: \(error)", source: "DefaultsClean")
        }
      }

      userDefaults.removePersistentDomain(forName: suiteName)
    }
  }

  func performIfNeeded() {
    // Gist Storage serves the flag from memory after the first read.
    guard gistStorage.get(PendingDefaultsCleanGistKey.self) == true else {
      return
    }

    guard isProtectedDataAvailable() else {
      return
    }

    lock.withLock {
      guard
        !performed,
        gistStorage.get(PendingDefaultsCleanGistKey.self) == true
      else {
        return
      }

      performed = true
      userDefaults.removePersistentDomain(forName: suiteName)

      do {
        try gistStorage.set(Optional<Bool>.none, for: PendingDefaultsCleanGistKey.self)
        VitalLogger.core.info("performed after first unlock", source: "DefaultsClean")
      } catch let error {
        // Not repeated in this process, since the suite may have been written to since.
        // The next launch repeats it, which loses that state, but not another user's.
        VitalLogger.core.error("failed to clear pending clean: \(error)", source: "DefaultsClean")
      }
    }
  }
}

enum PendingDefaultsCleanGistKey: GistKey {
  typealias T = Bool
  static var identifier: String { "vital_pending_defaults_clean" }
}
