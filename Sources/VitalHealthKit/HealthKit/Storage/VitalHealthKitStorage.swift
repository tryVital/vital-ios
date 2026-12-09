import HealthKit
@_spi(VitalSDKInternals) import VitalCore

protocol AnchorStorage {
  func read(key: String) -> StoredAnchor?
  var historicalSnapshot: HistoricalBackfill? { get }
}

extension AnchorStorage {
  var historicalSnapshot: HistoricalBackfill? { nil }
}

struct AnchorStorageOverlay: AnchorStorage {
  var historicalSnapshot: HistoricalBackfill? { wrapped.historicalSnapshot }
  let wrapped: AnchorStorage
  let uncommittedAnchors: [StoredAnchor]

  func read(key: String) -> StoredAnchor? {
    guard let anchor = uncommittedAnchors.first(where: { $0.key == key })
      else { return wrapped.read(key: key) }

    return anchor
  }
}

class VitalHealthKitStorage: AnchorStorage {

  private static let localSyncState = "local_sync_state"
  private static let appliedBackgroundDeliveryFrequencies = "applied_background_delivery_frequencies"

  private let anchorPrefix = "vital_anchor_"
  private let anchorsPrefix = "vital_anchors_"

  private let datePrefix = "vital_anchor_date_"

  private let flag = "vital_anchor_"

  private let initialSyncDone = "initial_sync_done"
  private let pauseSync = "pause_sync"

  private let storage: VitalBackStorage
  private let namespace: String

  init(storage: VitalBackStorage, namespace: String = "") {
    self.storage = storage
    self.namespace = namespace
  }

  var historicalSnapshot: HistoricalBackfill?

  func historicalStorage(for resource: RemappedVitalResource, backfill: HistoricalBackfill) -> VitalHealthKitStorage {
    let scoped = VitalHealthKitStorage(storage: storage, namespace: "history/\(resource.wrapped.backfillType.rawValue)/\(backfill.generation)/\(backfill.windowEnd.timeIntervalSinceReferenceDate)/")
    scoped.historicalSnapshot = backfill
    return scoped
  }

  func historicalBackfill(for resource: RemappedVitalResource) throws -> HistoricalBackfill? {
    let backfillType = resource.wrapped.backfillType.rawValue
    guard let data = storage.read("history-state/\(backfillType)") else {
      return nil
    }

    do {
      return try JSONDecoder().decode(HistoricalBackfill.self, from: data)
    } catch {
      VitalLogger.healthKit.error(
        "Failed to decode backfill for \(backfillType): \(error)",
        source: "HistoricalBackfill"
      )
      clearHistoricalBackfill(for: resource)
      return nil
    }
  }

  /// Reads the backfill for display only. Unlike `historicalBackfill(for:)`, it leaves
  /// undecodable state for sync to clear.
  func peekHistoricalBackfill(for backfillType: BackfillType) -> HistoricalBackfill? {
    guard let data = storage.read("history-state/\(backfillType.rawValue)") else {
      return nil
    }

    return try? JSONDecoder().decode(HistoricalBackfill.self, from: data)
  }

  func setHistoricalBackfill(_ backfill: HistoricalBackfill, for resource: RemappedVitalResource) throws {
    storage.store(try JSONEncoder().encode(backfill), "history-state/\(resource.wrapped.backfillType.rawValue)")
  }

  func clearHistoricalBackfill(for resource: RemappedVitalResource) {
    storage.remove("history-state/\(resource.wrapped.backfillType.rawValue)")
    clearHistoricalCursors(for: resource)
  }

  func historicalPull(for backfillType: BackfillType) -> HistoricalPull? {
    guard let data = storage.read("history-pull/\(backfillType.rawValue)") else {
      return nil
    }

    return try? JSONDecoder().decode(HistoricalPull.self, from: data)
  }

  func setHistoricalPull(_ pull: HistoricalPull, for backfillType: BackfillType) throws {
    storage.store(try JSONEncoder().encode(pull), "history-pull/\(backfillType.rawValue)")
  }

  func clearHistoricalPull(for backfillType: BackfillType) {
    storage.remove("history-pull/\(backfillType.rawValue)")
  }

  func clearHistoricalCursors(for resource: RemappedVitalResource) {
    let prefix = "history/\(resource.wrapped.backfillType.rawValue)/"
    for key in storage.dump().keys where key.hasPrefix(prefix) { storage.remove(key) }
  }

  func markHistoricalStageDone(for resource: RemappedVitalResource) {
    storage.flagResource(resource.wrapped)
  }
  
  func historicalStageDone(for resource: RemappedVitalResource) -> Bool {
    return storage.isResourceFlagged(resource.wrapped)
  }

  func setCompletedInitialSync() {
    storage.store(Data([0x01]), initialSyncDone)
  }

  func hasCompletedInitalSync() -> Bool {
    return storage.read(initialSyncDone) == Data([0x01])
  }
  
  func isLegacyType(for key: String) -> Bool {
    let anchor = self.read(key: key)
    return anchor?.vitalAnchors == nil && (anchor?.date != nil || anchor?.anchor != nil)
  }
  
  func isFirstTimeSycingType(for key: String) -> Bool {
    let anchor = self.read(key: key)
    return anchor?.vitalAnchors == nil && anchor?.date == nil && anchor?.anchor == nil
  }

  func shouldPauseSynchronization() -> Bool {
    // Default is nil; so this evaluate to false
    return storage.read(pauseSync) == Data([0x01])
  }

  func setPauseSynchronization(_ newValue: Bool) {
    storage.store(Data([newValue ? 0x01 : 0x0]), pauseSync)
  }
  
  func store(entity: StoredAnchor) {
    let anchorPrefix = namespace + anchorPrefix + entity.key
    let datePrefix = namespace + datePrefix + entity.key
    let anchorsPrefix = namespace + anchorsPrefix + entity.key

    if let anchor = entity.anchor,
       let data = try? NSKeyedArchiver.archivedData(withRootObject: anchor, requiringSecureCoding: true)
    {
      storage.store(data, anchorPrefix)
    }

    if
      let anchors = entity.vitalAnchors,
      let data = try? JSONEncoder().encode(anchors)
    {
      storage.store(data, anchorsPrefix)
    } else {
      storage.remove(anchorsPrefix)
    }

    if let date = entity.date {
      storage.storeDate(date, datePrefix)
    }
  }
  
  func read(key: String) -> StoredAnchor? {
    let anchorPrefix = namespace + anchorPrefix + key
    let datePrefix = namespace + datePrefix + key
    let anchorsPrefix = namespace + anchorsPrefix + key

    var storeAnchor: StoredAnchor = .init(key: key, anchor: nil, date: nil, vitalAnchors: nil)
    
    if
      let data = storage.read(anchorPrefix),
      let anchor = try? NSKeyedUnarchiver.unarchivedObject(ofClass: HKQueryAnchor.self, from: data)
    {
      storeAnchor.anchor = anchor
    }
    
    if let date = storage.readDate(datePrefix) {
      storeAnchor.date = date
    }
    
    if
      let data = storage.read(anchorsPrefix),
      let anchors = try? JSONDecoder().decode([VitalAnchor].self, from: data)
    {
      storeAnchor.vitalAnchors = anchors
    }
    
    if storeAnchor.anchor == nil && storeAnchor.date == nil && storeAnchor.vitalAnchors == nil {
      return nil
    }
    
    return storeAnchor
  }

  func getLocalSyncState() -> LocalSyncState? {
    guard let data = storage.read(Self.localSyncState) else {
      return nil
    }

    do {
      let encoder = JSONDecoder()
      encoder.dateDecodingStrategy = .iso8601
      return try encoder.decode(LocalSyncState.self, from: data)

    } catch let error {
      VitalLogger.healthKit.log(level: .error, "[Storage] Failed to decode HistoricalStage: \(error)")
      return nil
    }
  }

  func setLocalSyncState(_ newValue: LocalSyncState) throws {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    storage.store(try encoder.encode(newValue), Self.localSyncState)
  }

  var appliedBackgroundDeliveryFrequencies: [String: HKUpdateFrequency.RawValue] {
    get {
      guard let data = storage.read(Self.appliedBackgroundDeliveryFrequencies) else { return [:] }
      return (try? JSONDecoder().decode([String: HKUpdateFrequency.RawValue].self, from: data)) ?? [:]
    }
    set {
      if let data = try? JSONEncoder().encode(newValue) {
        storage.store(data, Self.appliedBackgroundDeliveryFrequencies)
      }
    }
  }

  func remove(key: String) {
    storage.remove(key)
  }

  func clean() {
    storage.clean()
  }

  func dump() -> [String: Any?] {
    storage.dump()
  }
}

struct StoredAnchor {
  var key: String
  var anchor: HKQueryAnchor?

  /// Used by the day summary process to determine when a summary was last computed.
  var date : Date?
  
  /// New approach (2.0)
  var vitalAnchors: [VitalAnchor]?

  /// There are more data to be fetched.
  var hasMore: Bool

  /// Transient reference to local artifacts that can be removed once this anchor
  /// has been successfully committed. This value is intentionally not persisted.
  var artifactDirectory: StoredAnchorArtifactDirectory?

  init(key: String, anchor: HKQueryAnchor?, date: Date?, vitalAnchors: [VitalAnchor]?, hasMore: Bool = false, artifactDirectory: StoredAnchorArtifactDirectory? = nil) {
    self.key = key
    self.anchor = anchor
    self.date = date
    self.vitalAnchors = vitalAnchors
    self.hasMore = hasMore
    self.artifactDirectory = artifactDirectory
  }
}

struct StoredAnchorArtifactDirectory: Hashable, Sendable {
  let id: String
}
