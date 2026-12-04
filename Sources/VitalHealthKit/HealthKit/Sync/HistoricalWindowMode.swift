import Foundation
@_spi(VitalSDKInternals) import VitalCore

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
    let state = try await client.getLocalSyncState(syncID: syncID)
    let pullID = try await registeredPullID(for: resource)

    let upload = UploadPolicy(
      stage: .historical(start: backfill.historyStart, end: backfill.historyEnd),
      timeZone: TimeZone(identifier: backfill.timeZone),
      emptyPayload: emptyPayload(for: resource.wrapped, workoutStream: state.params.workoutStream),
      failFast: true,
      historicalPullID: pullID,
      isFinal: { hasMore in
        !hasMore && backfill.isFinal && reportsProgress
      },
      prioritizedWindow: { hasMore in
        // The backend rejects a progress marker that no tracked pull can own.
        guard pullID != nil else {
          return nil
        }

        return backfill.prioritizedWindow(done: !hasMore, reportsProgress: reportsProgress)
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
    guard
      pull.pullID == nil,
      !pull.done
    else {
      return pull.pullID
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

  /// Another registration replaced our pull, e.g. another install of the app.
  /// The next window registers a new pull with a new key, so the latest registration wins.
  func forgetPullID(for resource: RemappedVitalResource) throws {
    let backfillType = HistoricalBackfill.pullResource(for: resource.wrapped).backfillType
    var pull = currentPull(backfillType)
    pull.pullID = nil
    pull.idempotencyKey = UUID()
    try client.storage.setHistoricalPull(pull, for: backfillType)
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

    // Only the resource that reports progress sends the final upload, so it closes the pull.
    // A window skipped after repeated failures also closes it, so nothing registers it again.
    if window.completed && reportsProgress {
      let backfillType = HistoricalBackfill.pullResource(for: resource.wrapped).backfillType
      var pull = currentPull(backfillType)
      pull.done = true
      try storage.setHistoricalPull(pull, for: backfillType)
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
