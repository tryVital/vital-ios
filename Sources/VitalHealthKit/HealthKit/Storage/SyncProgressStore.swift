@_spi(VitalSDKInternals) import VitalCore
import Foundation
import UIKit
import Combine

public struct SyncProgress: Codable {
  public var backfillTypes: [BackfillType: Resource] = [:]

  public init() {}

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.backfillTypes = Dictionary(
      uniqueKeysWithValues: (try container.decode([String: Resource].self, forKey: .backfillTypes))
        .map { (BackfillType(rawValue: $0.key), $0.value) }
    )
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(
      Dictionary(uniqueKeysWithValues: backfillTypes.map { ($0.key.rawValue, $0.value) }),
      forKey: .backfillTypes
    )
  }

  public enum CodingKeys: String, CodingKey {
    case backfillTypes
  }

  public enum SystemEventType: Int, Codable {
    case healthKitCalloutAppTerminating = 4
    case healthKitCalloutAppLaunching = 3
    case healthKitCalloutBackground = 0
    case healthKitCalloutForeground = 1
    case backgroundProcessingTask = 2

    /// A sync was deferred until the device is first unlocked, since sync state cannot be read
    /// before. The deferred sync runs once it is unlocked.
    case syncDeferredUntilFirstUnlock = 5
  }

  public struct Event<EventType: Equatable & Codable>: Codable, Identifiable {
    public let timestamp: Date
    public let type: EventType
    public var count: Int = 1
    public var errorDetails: String?

    public var id: Date { timestamp }

    public init(timestamp: Date, type: EventType, errorDetails: String? = nil) {
      self.timestamp = timestamp
      self.type = type
      self.errorDetails = errorDetails
    }
  }

  public enum SyncStatus: Int, Codable {
    case deprioritized = 0
    case started = 1
    case readChunk = 2
    case uploadedChunk = 3
    case noData = 6
    case error = 7
    case cancelled = 4
    case completed = 5
    case revalidatingSyncState = 8
    case timedOut = 9

    /// Error that is expected to happen occasionally.
    /// e.g. errors around data protection
    case expectedError = 10
    
    case connectionPaused = 11
    case connectionDestroyed = 12

    public var isInProgress: Bool {
      switch self {
      case .deprioritized, .started, .readChunk, .uploadedChunk, .revalidatingSyncState:
        // NOTE: prioritizeSync() relies on `.deprioritized` being considered as in progress here
        return true
      case .completed, .noData, .cancelled, .error, .timedOut, .expectedError, .connectionPaused, .connectionDestroyed:
        return false
      }
    }
  }

  public struct Sync: Codable, Identifiable {
    public let start: Date
    public var end: Date?
    public var tags: Set<SyncContextTag>
    public private(set) var statuses: [Event<SyncStatus>]
    public var dataCount: Int = 0

    public var lastStatus: SyncStatus {
      statuses.last!.type
    }

    public var id: Date { start }

    public init(start: Date, status: SyncStatus, tags: Set<SyncContextTag>, dataCount: Int = 0) {
      self.start = start
      self.statuses = [Event(timestamp: start, type: status)]
      self.tags = tags
      self.dataCount = dataCount
    }

    public mutating func append(_ status: SyncStatus, at timestamp: Date = Date(), errorDetails: String? = nil) {
      statuses.append(Event(timestamp: timestamp, type: status, errorDetails: errorDetails))
    }

    /// Keeps the first status and the latest `count` statuses.
    ///
    /// Historical windows of a whole backfill log into one sync, so it would otherwise grow
    /// with every window, chunk and retry.
    mutating func pruneStatuses(keepingLast count: Int) {
      guard statuses.count > count + 1 else {
        return
      }

      statuses.removeSubrange(1 ..< statuses.count - count)
    }

    public mutating func pruneDeprioritizedStatus(afterFirst count: Int) {
      let indicesToDelete = IndexSet(
        statuses.dropFirst(count).indices.filter { statuses[$0].type == .deprioritized }
      )

      guard !indicesToDelete.isEmpty else { return }
      statuses.remove(atOffsets: indicesToDelete)
    }
  }

  public struct SyncID: Hashable {
    public let resource: VitalResource
    public let start: Date
    public var tags: Set<SyncContextTag>

    public init(resource: VitalResource, tags: Set<SyncContextTag>, start: Date = Date()) {
      self.resource = resource
      self.tags = tags
      self.start = start
    }
  }

  public enum BackgroundDeliveryFrequency: String, Codable {
    case immediate
    case hourly
    case daily
    case weekly
  }

  /// The HealthKit background delivery registration of a resource.
  public struct BackgroundDelivery: Codable {
    /// The most frequent frequency among the sample types that feed the resource, or `nil` if none
    /// is registered. A delivery of any of them syncs the resource, so this is how often it can sync.
    ///
    /// A sample type that feeds several resources registers at the most frequent of their
    /// configured frequencies, so this can be more frequent than the resource's own.
    public let appliedFrequency: BackgroundDeliveryFrequency?

    public let updatedAt: Date
  }

  public struct Resource: Codable {
    public var syncs: [Sync] = []
    public var systemEvents: [Event<SystemEventType>] = []
    public var dataCount: Int = 0
    public var firstAsked: Date? = nil

    /// `nil` until background delivery is registered for the resource.
    public var backgroundDelivery: BackgroundDelivery? = nil

    /// The most recently updated sync of either lane.
    public var latestSync: Sync? {
      syncs.last
    }

    /// The most recently updated daily sync, falling back to `latestSync` before the first one.
    ///
    /// Historical windows run alongside daily syncs and log separately, so they must not hide
    /// the state of daily sync.
    public var latestDailySync: Sync? {
      syncs.last { !$0.tags.contains(.historicalStage) } ?? latestSync
    }

    /// The most recently updated historical stage sync.
    public var latestHistoricalSync: Sync? {
      syncs.last { $0.tags.contains(.historicalStage) }
    }

    mutating func with(_ action: (inout Self) -> Void) {
      action(&self)
    }
  }
}

final class SyncProgressStore {
  private let state = CurrentValueSubject<SyncProgress, Never>(SyncProgress())
  private var hasChanges = false
  private let lock = NSLock()

  static let shared = SyncProgressStore()

  private var cancellables: Set<AnyCancellable> = []
  private var multicaster: AnyPublisher<SyncProgress, Never>!

  init() {
    state.value = VitalGistStorage.shared.get(SyncProgressGistKey.self) ?? SyncProgress()

    NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)
      .sink { [weak self] _ in self?.flush() }
      .store(in: &cancellables)

    NotificationCenter.default.publisher(for: UIApplication.willTerminateNotification)
      .sink { [weak self] _ in self?.flush() }
      .store(in: &cancellables)

    Timer.publish(every: 10.0, on: RunLoop.main, in: .default)
      .autoconnect()
      .sink { [weak self] _ in self?.flush() }
      .store(in: &cancellables)
  }

  func get() -> SyncProgress {
    lock.withLock { state.value }
  }

  func publisher() -> some Publisher<SyncProgress, Never> {
    // Force all values to be received asynchronously.
    // This eliminates the possibility of deadlocks during subscriber callouts.
    state.receive(on: RunLoop.main)
  }

  func flush() {
    lock.withLock {
      if hasChanges {
        try? VitalGistStorage.shared.set(state.value, for: SyncProgressGistKey.self)
        hasChanges = false
      }
    }
  }

  func clear() {
    lock.withLock {
      state.value = SyncProgress()
      try? VitalGistStorage.shared.set(Optional<SyncProgress>.none, for: SyncProgressGistKey.self)
    }
  }

  func recordSync(_ id: SyncProgress.SyncID, _ status: SyncProgress.SyncStatus, errorDetails: String? = nil, dataCount: Int = 0) {
    var augmentedTags = id.tags
    insertAppStateTags(&augmentedTags)

    mutate(CollectionOfOne(id.resource.backfillType)) {
      let now = Date()

      let latestSync = $0.syncs.last
      let existingIndex: Int?
      if
        latestSync?.start == id.start
          || (status == .deprioritized && latestSync?.lastStatus == .deprioritized)
      {
        existingIndex = $0.syncs.count - 1
      } else {
        // Rolling and historical syncs can report progress for the same resource concurrently.
        existingIndex = $0.syncs.lastIndex { $0.start == id.start }
      }

      if let existingIndex {
        var sync = $0.syncs.remove(at: existingIndex)
        sync.append(status, at: now, errorDetails: errorDetails)
        sync.tags.formUnion(augmentedTags)
        sync.dataCount += dataCount

        switch status {
        case .completed, .error, .cancelled, .noData:
          sync.end = now

        case .started:
          sync.end = nil

        case .deprioritized:
          // Drop any deprioritized events beyond the first 10
          sync.pruneDeprioritizedStatus(afterFirst: 10)

        default:
          break
        }

        sync.pruneStatuses(keepingLast: maxStatusesPerSync)

        $0.syncs.append(sync)
      } else {
        // Each lane keeps its own most recent syncs, so frequent daily syncs never purge history.
        // `syncs` is ordered by last update, so the first match is the least recently updated.
        let isHistorical = id.tags.contains(.historicalStage)
        let syncs = $0.syncs
        let lane = syncs.indices.filter { index in
          syncs[index].tags.contains(.historicalStage) == isHistorical
        }
        let limit = isHistorical ? maxHistoricalSyncs : maxDailySyncs
        if lane.count > limit, let oldest = lane.first {
          $0.syncs.remove(at: oldest)
        }

        $0.syncs.append(
          SyncProgress.Sync(start: id.start, status: status, tags: augmentedTags, dataCount: dataCount)
        )
      }

      $0.dataCount += dataCount
    }
  }

  func recordAsk(_ resources: some Sequence<RemappedVitalResource>) {
    let date = Date()

    mutate(resources.map { $0.wrapped.backfillType }) {
      $0.firstAsked = date
    }
  }

  func recordSystem(_ resources: some Sequence<RemappedVitalResource>, _ eventType: SyncProgress.SystemEventType) {
    mutate(resources.map { $0.wrapped.backfillType }) {
      let now = Date()

      // Capture this new event if the event type is different or 2 seconds have elapsed.
      let appendsCount = $0.systemEvents.last.map { $0.type == eventType && now.timeIntervalSince($0.timestamp) <= 5.0 } ?? false

      if appendsCount {
        $0.systemEvents[$0.systemEvents.endIndex - 1].count += 1

      } else {
        if $0.systemEvents.count > 25 {
          $0.systemEvents.removeFirst()
        }

        $0.systemEvents.append(
          SyncProgress.Event(timestamp: now, type: eventType)
        )
      }
    }
  }

  /// Replaces the background delivery registration of every resource. Resources without an entry
  /// are no longer registered.
  ///
  /// A registration that has not changed keeps its `updatedAt`, and does not count as a change.
  func recordBackgroundDelivery(_ deliveries: [BackfillType: SyncProgress.BackgroundDelivery]) {
    lock.withLock {
      var copy = state.value
      var changed = false

      for backfillType in Set(copy.backfillTypes.keys).union(deliveries.keys) {
        let current = copy.backfillTypes[backfillType]?.backgroundDelivery
        let new = deliveries[backfillType]

        switch (current, new) {
        case (nil, nil):
          continue

        case let (current?, new?) where current.appliedFrequency == new.appliedFrequency:
          continue

        default:
          copy.backfillTypes[backfillType, default: SyncProgress.Resource()].backgroundDelivery = new
          changed = true
        }
      }

      guard changed else {
        return
      }

      state.value = copy
      hasChanges = true
    }
  }

  private func mutate(_ backfillTypes: some Sequence<BackfillType>, action: (inout SyncProgress.Resource) -> Void) {
    lock.withLock {
      var copy = state.value
      for backfillType in backfillTypes {
        copy.backfillTypes[backfillType, default: SyncProgress.Resource()]
          .with(action)
      }

      state.value = copy
      hasChanges = true
    }
  }
}

let maxStatusesPerSync = 100
let maxDailySyncs = 50
let maxHistoricalSyncs = 10

enum SyncProgressGistKey: GistKey {
  typealias T = SyncProgress

  static var identifier: String = "vital_healthkit_progress"
}

func insertAppStateTags(_ tags: inout Set<SyncContextTag>) {
  let appState = AppStateTracker.shared.state

  if appState.lowPowerMode {
    tags.insert(.lowPowerMode)
  }

  if appState.barRestricted {
    tags.insert(.barUnavailable)
  }

  switch appState.status {
  case .background:
    tags.insert(.background)
  case .foreground:
    tags.insert(.foreground)
  case .launching:
    tags.insert(.appLaunching)
  case .terminating:
    tags.insert(.appTerminating)
  }
}
