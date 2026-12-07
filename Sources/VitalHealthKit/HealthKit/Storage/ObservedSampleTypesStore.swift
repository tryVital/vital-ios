import Foundation
@_spi(VitalSDKInternals) import VitalCore

/// The identifiers of the sample types observed for background delivery.
///
/// HealthKit requires the observer queries to be set up synchronously during app launch, before
/// `application(_:didFinishLaunchingWithOptions:)` returns. The set of types to observe depends on
/// the authorization status, which cannot be checked synchronously. So the set from the last
/// check is stored in Gist Storage, which is readable before first unlock, and observed at launch.
struct ObservedSampleTypesStore {
  let gistStorage: VitalGistStorage

  init(gistStorage: VitalGistStorage = .shared) {
    self.gistStorage = gistStorage
  }

  func get() -> Set<String>? {
    gistStorage.get(ObservedSampleTypesGistKey.self)
  }

  func set(_ identifiers: Set<String>) {
    do {
      try gistStorage.set(identifiers, for: ObservedSampleTypesGistKey.self)
    } catch let error {
      VitalLogger.healthKit.error("failed to store observed types: \(error)", source: "BgDelivery")
    }
  }
}

enum ObservedSampleTypesGistKey: GistKey {
  typealias T = Set<String>
  static var identifier: String { "vital_healthkit_observed_sample_types" }
}
