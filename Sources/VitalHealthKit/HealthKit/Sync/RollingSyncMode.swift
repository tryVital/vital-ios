import Foundation
@_spi(VitalSDKInternals) import VitalCore

struct RollingSyncMode: SyncMode {
  let client: VitalHealthKitClient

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
      isFinal: { hasMore in !hasMore },
      chunk: { _ in nil }
    )

    return SyncPlan(
      instruction: instruction,
      state: state,
      anchors: client.storage,
      upload: upload,
      commit: {
        client.storage.markHistoricalStageDone(for: resource)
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

    if hasCompletedHistoricalStage {
      let dailyStart: Date
      if state.sampleQueryHistory {
        let overlapStart = Date.dateAgo(state.historicalStageAnchor, days: 7)
        dailyStart = min(currentEnd, max(historicalStart, overlapStart))
      } else {
        dailyStart = historicalStart
      }

      let instruction = SyncInstruction(stage: .daily, query: dailyStart ..< currentEnd)
      return (instruction, state)
    }

    let historicalEnd: Date
    if state.sampleQueryHistory {
      historicalEnd = state.historicalEndDate
    } else {
      historicalEnd = currentEnd
    }

    let query = historicalStart ..< historicalEnd
    let instruction = SyncInstruction(stage: .historical, query: query)
    try await client.beginHistoricalStage(resource, query: query, state: state)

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
