import Foundation
@_spi(VitalSDKInternals) import VitalCore

/// Catches up with Core SDK sign-outs that the Health SDK has not cleaned up for.
///
/// The Health SDK registers its sign-out cleanup when `VitalHealthKitClient.shared` is first used.
/// A sign-out that happens before that (e.g., an automatic sign-out at launch, or an explicit
/// sign-out before the Health SDK is touched), or one that is interrupted, would otherwise leave the
/// previous user's anchors and sync progress behind for the next user.
///
/// The Core SDK records a new sign-out epoch on every sign-out. The Health SDK records the epoch it
/// has last cleaned up for. A mismatch means a sign-out was missed.
struct SignOutCatchUp {
  let storage: VitalHealthKitStorage
  let configurationStore: HealthConfigurationStore
  let syncProgress: SyncProgressStore
  let gistStorage: VitalGistStorage

  init(
    storage: VitalHealthKitStorage,
    configurationStore: HealthConfigurationStore,
    syncProgress: SyncProgressStore = .shared,
    gistStorage: VitalGistStorage = .shared
  ) {
    self.storage = storage
    self.configurationStore = configurationStore
    self.syncProgress = syncProgress
    self.gistStorage = gistStorage
  }

  /// Must be called before any sync can start, since it clears persisted sync state synchronously.
  ///
  /// - returns: `true` if a missed sign-out has been cleaned up for.
  @discardableResult
  func catchUp(coreEpoch: UUID?) -> Bool {
    let cleanedUpEpoch = gistStorage.get(HealthSignOutEpochGistKey.self)

    guard coreEpoch != cleanedUpEpoch else {
      return false
    }

    VitalLogger.healthKit.info("catching up with a missed sign-out", source: "Reset")

    // Persisted parts of `resetAutoSync()` and of the sign-out task. In-memory state is fresh at
    // this point. Background delivery is left alone: with the configuration cleared, the Health SDK
    // is not configured, and the next configuration replaces the registration.
    storage.clean()
    syncProgress.clear()

    do {
      try configurationStore.set(nil)
    } catch let error {
      VitalLogger.healthKit.error("failed to clear configuration: \(error)", source: "Reset")
    }

    markCleanedUp(coreEpoch: coreEpoch)
    return true
  }

  /// Records that the Health SDK has cleaned up for the given Core SDK sign-out epoch.
  func markCleanedUp(coreEpoch: UUID?) {
    do {
      try gistStorage.set(coreEpoch, for: HealthSignOutEpochGistKey.self)
    } catch let error {
      VitalLogger.healthKit.error("failed to record sign-out epoch: \(error)", source: "Reset")
    }
  }
}

enum HealthSignOutEpochGistKey: GistKey {
  typealias T = UUID
  static var identifier: String { "vital_healthkit_signout_epoch" }
}
