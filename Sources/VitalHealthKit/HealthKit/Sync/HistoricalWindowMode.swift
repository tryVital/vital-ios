import Foundation
@_spi(VitalSDKInternals) import VitalCore

struct HistoricalWindowMode: SyncMode {
  let client: VitalHealthKitClient
  let backfill: HistoricalBackfill
  let reportsProgress: Bool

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
    guard try client.storage.historicalBackfill(for: resource)?.generation == backfill.generation else {
      throw CancellationError()
    }

    let state = try await client.getLocalSyncState(syncID: syncID)

    // Register the full historical stage before reading an individual window.
    if
      !client.storage.historicalStageDone(for: resource),
      resource.wrapped != .profile
    {
      let historicalStart = state.historicalStartDate(for: resource.wrapped)
      let query = historicalStart ..< state.historicalEndDate
      try await client.beginHistoricalStage(resource, query: query, state: state)
    }

    let upload = UploadPolicy(
      stage: .historical(start: backfill.historyStart, end: backfill.historyEnd),
      timeZone: TimeZone(identifier: backfill.timeZone),
      emptyPayload: emptyPayload(for: resource.wrapped, workoutStream: state.params.workoutStream),
      failFast: true,
      isFinal: { hasMore in
        !hasMore && backfill.isFinal && reportsProgress
      },
      chunk: { hasMore in
        backfill.chunk(isLastBatch: !hasMore, reportsProgress: reportsProgress)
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

  private func checkpoint(_ resource: RemappedVitalResource) throws -> Bool {
    let storage = client.storage
    guard try storage.historicalBackfill(for: resource)?.generation == backfill.generation else {
      throw CancellationError()
    }

    var window = backfill
    window.advance()
    try storage.setHistoricalBackfill(window, for: resource)
    storage.clearHistoricalCursors(for: resource)

    if window.completed {
      storage.markHistoricalStageDone(for: resource)
    }

    return window.completed
  }

  func willEndSuccessfulSync() {}

  func didEndSuccessfulSync(
    _ resource: RemappedVitalResource,
    _ tags: Set<SyncContextTag>,
    state: LocalSyncState,
    configuration: VitalHealthKitClient.Configuration
  ) async {}
}
