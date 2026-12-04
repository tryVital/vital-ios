import Foundation
@_spi(VitalSDKInternals) import VitalCore

enum SyncLane: String, Codable, Hashable, Sendable {
  case rolling
  case history
}

struct SyncSerializerKey: Hashable {
  let resource: RemappedVitalResource
  let lane: SyncLane
}

enum SyncRunOutcome {
  case completed
  case failed(Error)
  case skipped

  var isCompleted: Bool {
    if case .completed = self {
      return true
    }

    return false
  }
}

protocol SyncMode {
  var lane: SyncLane { get }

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
  let historicalPullID: UUID?
  let isFinal: (_ hasMore: Bool) -> Bool
  let prioritizedWindow: (_ hasMore: Bool) -> SDKPrioritizedWindow?
  let skippedWindows: (_ hasMore: Bool) -> [SDKSkippedWindow]?
}
