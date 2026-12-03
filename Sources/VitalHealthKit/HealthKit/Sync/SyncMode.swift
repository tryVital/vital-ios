import Foundation
@_spi(VitalSDKInternals) import VitalCore

protocol SyncMode {
  func admit(_ resource: RemappedVitalResource, _ tags: Set<SyncContextTag>) async throws -> Bool
  func plan(_ resource: RemappedVitalResource, syncID: inout SyncProgress.SyncID) async throws -> SyncPlan?

  // Retries are scheduled before progress reporting ends.
  func didComplete()

  // Follow-up syncs can acquire the resource serializer after it has been released.
  func didSucceed(
    _ resource: RemappedVitalResource,
    _ tags: Set<SyncContextTag>,
    state: LocalSyncState,
    configuration: VitalHealthKitClient.Configuration
  ) async
}

struct SyncPlan {
  let instruction: SyncInstruction
  let state: LocalSyncState
  let anchors: VitalHealthKitStorage
  let upload: UploadPolicy

  // Returns whether the historical stage is complete after this run.
  let commit: () throws -> Bool

  var sleepContextBounds: Range<Date>? {
    guard state.sampleQueryHistory else {
      return nil
    }

    let end = state.ingestionEnd ?? Date()
    return state.ingestionStart ..< end
  }
}

struct UploadPolicy {
  let stage: TaggedPayload.Stage
  let timeZone: TimeZone?
  let emptyPayload: ProcessedResourceData?
  let failFast: Bool
  let isFinal: (_ hasMore: Bool) -> Bool
  let chunk: (_ hasMore: Bool) -> SDKHistoricalChunk?
}
