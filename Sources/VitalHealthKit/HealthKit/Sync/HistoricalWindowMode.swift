import Foundation
@_spi(VitalSDKInternals) import VitalCore

/// A failure before the window is read, e.g. refreshing the sync state or registering the pull.
/// It says nothing about the window's data, so it never counts toward skipping the window.
struct HistoricalWindowSetupError: Error, CustomStringConvertible {
  let underlying: Error

  var description: String {
    String(describing: underlying)
  }
}

struct HistoricalWindowMode: SyncMode {
  let client: VitalHealthKitClient
  let backfill: HistoricalBackfill
  let reportsProgress: Bool
  let lane = SyncLane.history

  func syncID(for resource: RemappedVitalResource, tags: Set<SyncContextTag>) -> SyncProgress.SyncID {
    SyncProgress.SyncID(
      resource: resource.wrapped,
      tags: tags.union([.historicalStage]),
      start: backfill.logStart
    )
  }

  func admit(_ resource: RemappedVitalResource, _ tags: Set<SyncContextTag>) async throws -> Bool {
    true
  }

  func plan(_ resource: RemappedVitalResource, syncID: SyncProgress.SyncID) async throws -> SyncPlan? {
    // A reset or sign-out may have replaced this backfill since the scheduler read it.
    _ = try currentWindow(for: resource)
    let state: LocalSyncState
    let pullID: UUID?
    do {
      state = try await client.getLocalSyncState(syncID: syncID)
      pullID = try await registeredPullID(for: resource)
    } catch let error as CancellationError {
      throw error
    } catch {
      throw HistoricalWindowSetupError(underlying: error)
    }

    let skippedWindows = reportedSkippedWindows(for: resource, pullID: pullID)
    let isFinal = { (hasMore: Bool) in
      !hasMore && backfill.isFinal && reportsProgress
    }

    let upload = UploadPolicy(
      stage: .historical(start: backfill.historyStart, end: backfill.historyEnd),
      timeZone: TimeZone(identifier: backfill.timeZone),
      emptyPayload: emptyPayload(for: resource.wrapped, workoutStream: state.params.workoutStream),
      failFast: true,
      historicalPullID: pullID,
      isFinal: isFinal,
      prioritizedWindow: { hasMore in
        // The backend rejects a progress marker that no tracked pull can own.
        guard pullID != nil else {
          return nil
        }

        return backfill.prioritizedWindow(done: !hasMore, reportsProgress: reportsProgress)
      },
      skippedWindows: { hasMore in
        // The backend accepts skipped windows only on the final upload.
        guard isFinal(hasMore) else {
          return nil
        }

        return skippedWindows
      }
    )

    return SyncPlan(
      instruction: SyncInstruction(stage: .historical, query: backfill.query),
      state: state,
      anchors: client.storage.historicalStorage(for: resource, backfill: backfill),
      upload: upload,
      commit: { try checkpoint(resource) }
    )
  }

  /// Returns the shared pull's ID, registering the pull first if the backend is not tracking it yet,
  /// e.g. the connection was paused at the last registration.
  private func registeredPullID(for resource: RemappedVitalResource) async throws -> UUID? {
    let storage = client.storage
    let backfillType = HistoricalBackfill.pullResource(for: resource.wrapped).backfillType
    var pull = currentPull(backfillType)
    if let pullID = pull.pullID {
      return pullID
    }

    pull.pullID = try await client.beginHistoricalStage(
      backfillType,
      query: backfill.historyStart ..< backfill.historyEnd,
      idempotencyKey: pull.idempotencyKey
    )
    _ = try currentWindow(for: resource)
    try storage.setHistoricalPull(pull, for: backfillType)
    return pull.pullID
  }

  /// The pull's skipped windows, if any. The backend accepts them only for a tracked pull.
  private func reportedSkippedWindows(for resource: RemappedVitalResource, pullID: UUID?) -> [SDKSkippedWindow]? {
    let backfillType = HistoricalBackfill.pullResource(for: resource.wrapped).backfillType
    let skippedWindows = currentPull(backfillType).skippedWindows
    guard
      pullID != nil,
      !skippedWindows.isEmpty
    else {
      return nil
    }

    return skippedWindows
  }

  /// The stored pull for this backfill's range. A new range starts a new pull.
  private func currentPull(_ backfillType: BackfillType) -> HistoricalPull {
    if
      let pull = client.storage.historicalPull(for: backfillType),
      pull.historyStart == backfill.historyStart,
      pull.historyEnd == backfill.historyEnd
    {
      return pull
    }

    return HistoricalPull(historyStart: backfill.historyStart, historyEnd: backfill.historyEnd)
  }

  /// The backend no longer accepts our pull: another registration replaced it (e.g. another install),
  /// or it never registered our key. The next window registers a new pull with a new key,
  /// so the latest registration wins.
  func forgetPullID(for resource: RemappedVitalResource) throws {
    let backfillType = HistoricalBackfill.pullResource(for: resource.wrapped).backfillType
    var pull = currentPull(backfillType)
    pull.pullID = nil
    pull.idempotencyKey = UUID()
    try client.storage.setHistoricalPull(pull, for: backfillType)
  }

  /// Records this window as skipped on the pull, then advances past it.
  ///
  /// The pull's final upload reports every skipped window, and the backend marks the pull as failed.
  /// A skipped window never sends its `prioritized_window` success marker: the backend would announce
  /// the recent window as ready without its data. A skipped oldest window still sends the final
  /// upload, empty, so the backend can settle the pull. Throws, without advancing, if that upload fails.
  func closeSkippedWindow(_ resource: RemappedVitalResource, failure: WindowFailure) async throws {
    _ = try currentWindow(for: resource)
    try recordSkippedWindow(resource, failure: failure)

    let isFinal = backfill.isFinal && reportsProgress
    if isFinal, let payload = Self.emptyHistoricalPayload(for: resource.wrapped) {
      let pullID = try await registeredPullID(for: resource)
      try await client.vitalClient.post(
        payload,
        .historical(start: backfill.historyStart, end: backfill.historyEnd),
        .appleHealthKit,
        TimeZone(identifier: backfill.timeZone) ?? .current,
        true,
        nil,
        pullID,
        reportedSkippedWindows(for: resource, pullID: pullID)
      )
    }

    // The stream worklist is drained across windows, so the workouts that failed this window
    // would fail every later one. Their streams are reported lost with this window.
    if resource.wrapped == .workoutStream {
      let worklist = WorkoutStreamWorklistStore.shared
      let lost = await worklist.snapshot(lane: .history).map(\.id)
      await worklist.remove(lost, lane: .history)
    }

    try checkpoint(resource)
  }

  /// Adds this window to the pull's skipped windows, once.
  private func recordSkippedWindow(_ resource: RemappedVitalResource, failure: WindowFailure) throws {
    let backfillType = HistoricalBackfill.pullResource(for: resource.wrapped).backfillType
    var pull = currentPull(backfillType)
    let skippedWindow = SDKSkippedWindow(
      startDate: backfill.windowStart,
      endDate: backfill.windowEnd,
      errorType: failure.errorType,
      errorDetails: failure.errorDetails
    )

    guard !pull.skippedWindows.contains(skippedWindow) else {
      return
    }

    pull.skippedWindows.append(skippedWindow)
    try client.storage.setHistoricalPull(pull, for: backfillType)
  }

  /// An empty upload to the endpoint that the resource's history uploads to.
  static func emptyHistoricalPayload(for resource: VitalResource) -> ProcessedResourceData? {
    switch resource {
    case .profile:
      return nil
    case .body:
      return .summary(.body(BodyPatch(timeZones: [:])))
    case .activity:
      return .summary(.activity(ActivityPatch(activities: [])))
    case .sleep:
      return .summary(.sleep(SleepPatch(sleep: [])))
    case .workout:
      return .summary(.workout(WorkoutPatch(workouts: [])))
    case .workoutStream:
      return .summary(.workoutStream(WorkoutStreamPatch(workouts: [])))
    case .menstrualCycle:
      return .summary(.menstrualCycle(MenstrualCyclePatch(cycles: [])))
    case .meal:
      return .summary(.meal(MealPatch(meals: [])))
    case .electrocardiogram:
      return .summary(.electrocardiogram([]))
    case .vitals(.bloodOxygen):
      return .timeSeries(.bloodOxygen([]))
    case .vitals(.bloodPressure):
      return .timeSeries(.bloodPressure([]))
    case .vitals(.glucose):
      return .timeSeries(.glucose([]))
    case .vitals(.heartRate):
      return .timeSeries(.heartRate([]))
    case .vitals(.heartRateVariability):
      return .timeSeries(.heartRateVariability([]))
    case .vitals(.mindfulSession):
      return .timeSeries(.mindfulSession([]))
    case .vitals(.temperature):
      return .timeSeries(.temperature([]))
    case .vitals(.respiratoryRate):
      return .timeSeries(.respiratoryRate([]))
    case .nutrition(.water):
      return .timeSeries(.nutrition(.water([])))
    case .nutrition(.caffeine):
      return .timeSeries(.nutrition(.caffeine([])))
    case .individual(.activeEnergyBurned):
      return .timeSeries(.caloriesActive([]))
    case .individual(.basalEnergyBurned):
      return .timeSeries(.caloriesBasal([]))
    case .individual(.steps):
      return .timeSeries(.steps([]))
    case .individual(.distance):
      return .timeSeries(.distance([]))
    case .individual(.floorsClimbed):
      return .timeSeries(.floorsClimbed([]))
    case .individual(.vo2Max):
      return .timeSeries(.vo2Max([]))
    case .individual(.wheelchairPush):
      return .timeSeries(.wheelchairPush([]))
    case .individual(.exerciseTime), .individual(.weight), .individual(.bodyFat),
        .individual(.bodyMassIndex), .individual(.waistCircumference), .individual(.leanBodyMass):
      // Remapped into `.activity` or `.body` before syncing.
      return nil
    case .afibBurden:
      return .timeSeries(.afibBurden([]))
    case .heartRateAlert:
      return .timeSeries(.heartRateAlert([]))
    case .standHour:
      return .timeSeries(.standHour([]))
    case .standDuration:
      return .timeSeries(.standDuration([]))
    case .sleepApneaAlert:
      return .timeSeries(.sleepApneaAlert([]))
    case .sleepBreathingDisturbance:
      return .timeSeries(.sleepBreathingDisturbance([]))
    case .forcedExpiratoryVolume1:
      return .timeSeries(.forcedExpiratoryVolume1([]))
    case .forcedVitalCapacity:
      return .timeSeries(.forcedVitalCapacity([]))
    case .peakExpiratoryFlowRate:
      return .timeSeries(.peakExpiratoryFlowRate([]))
    case .inhalerUsage:
      return .timeSeries(.inhalerUsage([]))
    case .fall:
      return .timeSeries(.fall([]))
    case .uvExposure:
      return .timeSeries(.uvExposure([]))
    case .daylightExposure:
      return .timeSeries(.daylightExposure([]))
    case .handwashing:
      return .timeSeries(.handwashing([]))
    case .basalBodyTemperature:
      return .timeSeries(.basalBodyTemperature([]))
    case .heartRateRecoveryOneMinute:
      return .timeSeries(.heartRateRecoveryOneMinute([]))
    }
  }

  // Empty aggregate queries still need an upload to mark historical progress.
  private func emptyPayload(for resource: VitalResource, workoutStream: Bool) -> ProcessedResourceData? {
    switch resource {
    case .body:
      return .summary(.body(BodyPatch(timeZones: [:])))

    case .activity:
      return .summary(.activity(ActivityPatch(activities: [])))

    case .workoutStream where workoutStream:
      return .summary(.workoutStream(WorkoutStreamPatch(workouts: [])))

    default:
      return nil
    }
  }

  @discardableResult
  func checkpoint(_ resource: RemappedVitalResource) throws -> Bool {
    let storage = client.storage
    var window = try currentWindow(for: resource)
    window.advance()
    try storage.setHistoricalBackfill(window, for: resource)
    storage.clearHistoricalCursors(for: resource)

    if window.completed {
      storage.markHistoricalStageDone(for: resource)
    }

    return window.completed
  }

  private func currentWindow(for resource: RemappedVitalResource) throws -> HistoricalBackfill {
    guard
      let window = try client.storage.historicalBackfill(for: resource),
      window.generation == backfill.generation,
      window.windowEnd == backfill.windowEnd,
      !window.completed
    else {
      throw CancellationError()
    }

    return window
  }

  func willEndSuccessfulSync() {}

  func didEndSuccessfulSync(
    _ resource: RemappedVitalResource,
    _ tags: Set<SyncContextTag>,
    state: LocalSyncState,
    configuration: VitalHealthKitClient.Configuration
  ) async {}
}
