import Foundation
@_spi(VitalSDKInternals) import VitalCore

protocol SyncMode {
  func syncID(for resource: RemappedVitalResource, tags: Set<SyncContextTag>) -> SyncProgress.SyncID
  func admit(_ resource: RemappedVitalResource, _ tags: Set<SyncContextTag>) async throws -> Bool
  func plan(_ resource: RemappedVitalResource, syncID: SyncProgress.SyncID) async throws -> SyncPlan?

  /// Called on success before progress reporting ends.
  func willEndSuccessfulSync()

  /// Called on success after releasing the resource serializer, provided the task has not been cancelled.
  func didEndSuccessfulSync(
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
