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
    var window = try currentWindow(for: resource)
    let state = try await client.getLocalSyncState(syncID: syncID)

    // Without a pull ID the backend is not tracking this backfill yet,
    // e.g. the connection was paused when we last registered. Try again.
    if window.pullID == nil {
      let pullResource = HistoricalBackfill.pullResource(for: resource.wrapped)
      let pullID = try await client.beginHistoricalStage(
        pullResource.backfillType,
        query: backfill.historyStart ..< backfill.historyEnd
      )
      window = try currentWindow(for: resource)
      window.pullID = pullID
      try client.storage.setHistoricalBackfill(window, for: resource)
    }

    let pullID = window.pullID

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
