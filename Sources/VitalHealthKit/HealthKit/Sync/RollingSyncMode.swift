import Foundation
@_spi(VitalSDKInternals) import VitalCore

struct RollingSyncMode: SyncMode {
  let client: VitalHealthKitClient
  let lane = SyncLane.rolling

  func syncID(for resource: RemappedVitalResource, tags: Set<SyncContextTag>) -> SyncProgress.SyncID {
    SyncProgress.SyncID(resource: resource.wrapped, tags: tags)
  }

  func admit(_ resource: RemappedVitalResource, _ tags: Set<SyncContextTag>) async throws -> Bool {
    try await client.prioritizeSync(resource, tags)
  }

  func plan(_ resource: RemappedVitalResource, syncID: SyncProgress.SyncID) async throws -> SyncPlan? {
    let (instruction, state) = try await computeSyncInstruction(resource, syncID: syncID)

    // An ingestion end at or before the fixed cutoff leaves no permitted daily interval.
    if
      state.sampleQueryHistory,
      instruction.stage == .daily,
      instruction.query.isEmpty
    {
      return nil
    }

    let upload = UploadPolicy(
      stage: instruction.taggedPayloadStage,
      timeZone: nil,
      emptyPayload: nil,
      failFast: false,
      historicalPullID: nil,
      isFinal: { hasMore in !hasMore },
      prioritizedWindow: { _ in nil },
      skippedWindows: { _ in nil }
    )

    return SyncPlan(
      instruction: instruction,
      state: state,
      anchors: client.storage,
      upload: upload,
      commit: {
        if !state.sampleQueryHistory {
          client.storage.markHistoricalStageDone(for: resource)
        }

        return true
      }
    )
  }

  private func computeSyncInstruction(
    _ resource: RemappedVitalResource,
    syncID: SyncProgress.SyncID
  ) async throws -> (SyncInstruction, LocalSyncState) {
    let state = try await client.getLocalSyncState(syncID: syncID)
    let hasCompletedHistoricalStage = client.storage.historicalStageDone(for: resource)
      || resource.wrapped == .profile
    let currentEnd = state.ingestionEnd ?? Date()
    let historicalStart = state.historicalStartDate(for: resource.wrapped)

    if state.sampleQueryHistory {
      let overlapStart = Date.dateAgo(state.historicalStageAnchor, days: 7)
      let dailyStart = min(currentEnd, max(historicalStart, overlapStart))
      let instruction = SyncInstruction(stage: .daily, query: dailyStart ..< currentEnd)
      return (instruction, state)
    }

    let query = historicalStart ..< currentEnd
    if hasCompletedHistoricalStage {
      return (SyncInstruction(stage: .daily, query: query), state)
    }

    let instruction = SyncInstruction(stage: .historical, query: query)
    // No key: the legacy stage stays untracked by the backend, exactly as before historical progress.
    // Its uploads carry no pull ID, and workout streams upload with a range of their own.
    _ = try await client.beginHistoricalStage(
      resource.wrapped.backfillType,
      query: query,
      idempotencyKey: nil
    )

    return (instruction, state)
  }

  func willEndSuccessfulSync() {
    client.scheduleDeprioritizedResourceRetries()
  }

  func didEndSuccessfulSync(
    _ resource: RemappedVitalResource,
    _ tags: Set<SyncContextTag>,
    state: LocalSyncState,
    configuration: VitalHealthKitClient.Configuration
  ) async {
    // Wait until workout sync has ended so stream extraction can pass prioritization.
    guard
      resource.wrapped == .workout,
      state.params.workoutStream,
      configuration.mode.isAutomatic
    else {
      return
    }

    await client.attemptPendingWorkoutStreamSync(tags)
  }
}
