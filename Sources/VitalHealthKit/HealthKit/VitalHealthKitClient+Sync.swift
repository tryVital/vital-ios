import Foundation
import Combine
import os.log
@_spi(VitalSDKInternals) import VitalCore

private let workoutStreamDrain = ParkingLot().semaphore

extension VitalHealthKitClient {
  /// Runs rolling sync for one resource, including the historical stage on legacy connections.
  func sync(_ resource: RemappedVitalResource, _ tags: Set<SyncContextTag>) async {
    await run(resource, tags, mode: RollingSyncMode(client: self))
  }

  /// Gives windowed history the rest of a batch's budget, after the batch's rolling syncs.
  ///
  /// History is scheduled across all resources, so any resource with pending history
  /// warrants a nudge, not only the ones in the batch.
  func nudgeHistory(_ tags: Set<SyncContextTag>) async {
    guard
      !Task.isCancelled,
      protectedData.isAvailable,
      !pauseSynchronization
    else {
      return
    }

    let claimedResource = VitalResource.all
      .lazy
      .map(VitalHealthKitStore.remapResource)
      .first(where: history.claims)

    guard let claimedResource else {
      return
    }

    let resource = claimedResource.wrapped
    let historicalTags = tags.union([.historicalStage])
    var historicalSyncID = SyncProgress.SyncID(resource: resource, tags: historicalTags)
    do {
      if let backfill = try storage.historicalBackfill(for: claimedResource) {
        historicalSyncID = SyncProgress.SyncID(
          resource: resource,
          tags: historicalTags,
          start: backfill.logStart
        )
      }

      try await history.nudge(tags)
    } catch {
      SyncProgressStore.shared.recordError(historicalSyncID, error, context: "Historical windows")
    }
  }

  @discardableResult
  func run<Mode: SyncMode>(
    _ remappedResource: RemappedVitalResource,
    _ tags: Set<SyncContextTag>,
    mode: Mode
  ) async -> SyncRunOutcome {
    let progressStore = SyncProgressStore.shared
    let resource = remappedResource.wrapped
    let syncID = mode.syncID(for: remappedResource, tags: tags)

    // A cancelled sync, e.g. by sign-out, must not be deferred for the next user.
    guard !Task.isCancelled else {
      return .skipped
    }

    guard protectedData.isAvailable else {
      // Sync state reads empty before first unlock. The sync resumes once it is available.
      VitalLogger.healthKit.info("[\(resource.logDescription)] deferred until first unlock", source: "Sync")

      // Recorded before registering, so that the handler finds it.
      resourcesDeferredUntilUnlock.insert(remappedResource)
      // Sync progress is stored without file protection, so it can be recorded before first unlock.
      progressStore.recordSystem(CollectionOfOne(remappedResource), .syncDeferredUntilFirstUnlock)

      let isAvailable = protectedData.isAvailable(orOnceAvailable: { [weak self] in
        self?.syncDeferredResources()
      })

      if isAvailable {
        syncDeferredResources()
      }

      return .skipped
    }

    guard canStartSync(resource) else {
      return .skipped
    }

    return await perform(remappedResource, tags, mode: mode, syncID: syncID, progressStore: progressStore)
  }

  private func canStartSync(_ resource: VitalResource) -> Bool {
    let description = resource.logDescription

    guard Task.isCancelled == false else {
      VitalLogger.healthKit.info("[\(description)] skipped (cancelled)", source: "Sync")
      return false
    }

    guard pauseSynchronization == false else {
      VitalLogger.healthKit.info("[\(description)] skipped (sync paused)", source: "Sync")
      return false
    }

    return true
  }

  @discardableResult
  private func perform<Mode: SyncMode>(
    _ remappedResource: RemappedVitalResource,
    _ tags: Set<SyncContextTag>,
    mode: Mode,
    syncID initialSyncID: SyncProgress.SyncID,
    progressStore: SyncProgressStore
  ) async -> SyncRunOutcome {
    let progressReporter = SyncProgressReporter.shared
    let resource = remappedResource.wrapped
    let description = resource.logDescription
    var syncID = initialSyncID

    let serializerKey = SyncSerializerKey(resource: remappedResource, lane: mode.lane)
    let parkingLot = self.syncSerializerLock.withLock {
      if let parkingLot = self.syncSerializer[serializerKey] {
        return parkingLot
      }

      let newLot = ParkingLot()
      self.syncSerializer[serializerKey] = newLot
      return newLot
    }

    // Only one sync per resource and lane can run at a time.
    //
    // All other subsequent callers would just wait in the ParkingLot until the sync work is done.
    //
    // This defends the SDK against flood of HKObserverQuery callouts, presumably caused by some
    // apps saving each HKSample individually, rather than in batches.
    // (e.g., Oura as at July 2024)
    guard parkingLot.tryTo(.enable) else {
      VitalLogger.healthKit.info("[\(description)] +1 parked; \(tags)", source: "Sync")

      // Throw CancellationError, which we can gracefully ignore.
      try? await parkingLot.parkIfNeeded()

      VitalLogger.healthKit.info("[\(description)] -1 parked; \(tags)", source: "Sync")
      return .skipped
    }
    var holdsParkingLot = true
    defer {
      if holdsParkingLot {
        _ = parkingLot.tryTo(.disable)
      }
    }

    defer { progressStore.flush() }

    let canProceed: Bool

    do {
      canProceed = try await mode.admit(remappedResource, tags)
    } catch let error {
      progressStore.recordError(syncID, error, context: "prioritizeSync")
      if error is CancellationError {
        return .skipped
      }

      return .failed(error)
    }

    guard canProceed else {
      VitalLogger.healthKit.info("[\(description)] skipped (sync deprioritized)", source: "Sync")
      progressStore.recordSync(syncID, .deprioritized)
      return .skipped
    }

    guard Task.isCancelled == false else {
      VitalLogger.healthKit.info("[\(description)] skipped (cancelled)", source: "Sync")
      return .skipped
    }

    VitalLogger.healthKit.info("[\(description)] begin \(tags)", source: "Sync")

    guard let configuration = configuration.value else {
      VitalLogger.healthKit.info("[\(description)] configuration unavailable", source: "Sync")
      return .skipped
    }

    // Make sure the entry in UserHistoryStore for today is up to date.
    UserHistoryStore.shared.record(TimeZone.current)

    // IMPORTANT: Must be called on ALL exit paths below.
    // Pay extra attention when doing early exits with returns and throws.
    func syncEnded(success: Bool) async {
      if success {
        mode.willEndSuccessfulSync()
      }

      await progressReporter.syncEnded(syncID)
    }

    let plan: SyncPlan?

    do {
      plan = try await mode.plan(remappedResource, syncID: syncID)
      if plan?.instruction.stage == .historical {
        syncID.tags.insert(.historicalStage)
      }
    } catch let error {
      progressStore.recordError(syncID, error, context: "[\(description)] sync instruction")
      await syncEnded(success: false)
      if error is CancellationError {
        return .skipped
      }

      return .failed(error)
    }

    guard Task.isCancelled == false else {
      progressStore.recordSync(syncID, .cancelled)
      await syncEnded(success: false)
      return .skipped
    }

    progressStore.recordSync(syncID, .started)
    progressReporter.syncBegin(syncID)

    guard let plan else {
      VitalLogger.healthKit.info("[\(description)] nothing to sync (empty daily range)", source: "Sync")
      progressStore.recordSync(syncID, .noData)
      _status.send(.nothingToSync(resource))
      await syncEnded(success: true)
      return .completed
    }

    let instruction = plan.instruction
    let state = plan.state
    let upload = plan.upload

    VitalLogger.healthKit.info("[\(description)] \(instruction)", source: "Sync")

    // Signal syncing (so the consumer can convey it to the user)
    _status.send(.syncing(resource))

    @Sendable func readStep(
      uncommittedAnchors: [StoredAnchor]
    ) async throws -> (ProcessedResourceData?, [StoredAnchor], hasMore: Bool) {
      try Task.checkCancellation()

      let queryChunkSizes: UserSDKHealthKitQueryChunkSizes
      if AppStateTracker.shared.state.status == .background {
        queryChunkSizes = state.params.queryChunkSizesBackground
      } else {
        queryChunkSizes = state.params.queryChunkSizesForeground
      }

      let readOptions = ReadOptions(
        perDeviceActivityTS: state.perDeviceActivityTS,
        sleepDataAllowlist: configuration.sleepDataAllowlist,
        queryChunkSizes: queryChunkSizes,
        workoutStream: state.params.workoutStream,
        workoutHeartRate: state.params.workoutHeartRate,
        workoutStreamConcurrency: state.params.workoutStreamConcurrency,
        sleepContextBounds: plan.sleepContextBounds,
        timeZone: upload.timeZone,
        workoutStreamLane: mode.lane
      )
      let anchors = AnchorStorageOverlay(wrapped: plan.anchors, uncommittedAnchors: uncommittedAnchors)
      let (data, updatedAnchors) = try await store.readResource(remappedResource, instruction, anchors, readOptions)
      try Task.checkCancellation()

      // Continue the loop if any anchor reports hasMore=true.
      let hasMore = updatedAnchors.contains(where: \.hasMore)

      return (data, updatedAnchors, hasMore)
    }

    @Sendable func uploadStep(
      data: ProcessedResourceData?,
      anchors: [StoredAnchor],
      hasMore: Bool
    ) async throws -> Int {
      try Task.checkCancellation()

      // We skip empty POST only in daily stage.
      // Empty POST is sent for historical stage, so we would consistently emit
      // historical.data.*.created events.
      guard
        let data = data ?? upload.emptyPayload,
        instruction.stage == .historical || data.shouldSkipPost == false
      else {

        VitalLogger.healthKit.info("[\(description)] no data to upload", source: "Sync")
        _status.send(.nothingToSync(resource))

        return 0
      }

      let emptySuffix = data.shouldSkipPost ? ",empty" : ""
      VitalLogger.healthKit.info("[\(description)] begin upload: \(instruction.stage)\(emptySuffix)", source: "Sync")

      // Tagged payloads use the user's timezone.
      try await vitalClient.post(
        data,
        upload.stage,
        .appleHealthKit,
        upload.timeZone ?? .current,
        upload.isFinal(hasMore),
        upload.prioritizedWindow(hasMore),
        upload.historicalPullID,
        upload.skippedWindows(hasMore)
      )

      switch data {
      case let .summary(.workout(patch)) where resource == .workout && state.params.workoutStream:
        await workoutStreamWorklist.enqueue(patch.workouts, lane: mode.lane)

      case let .summary(.workoutStream(patch)) where resource == .workoutStream:
        await workoutStreamWorklist.complete(patch.workouts.map(\.id), lane: mode.lane)

      default:
        break
      }

      // Save the anchor after a successful upload.
      anchors.forEach(plan.anchors.store(entity:))
      for anchor in anchors {
        if let artifactDirectory = anchor.artifactDirectory {
          await WorkoutStreamStagingStore.shared.deleteArtifactDirectory(artifactDirectory)
        }
      }

      // Signal success
      _status.send(.successSyncing(resource, data))

      VitalLogger.healthKit.info("[\(description)] completed: \(hasMore ? "hasMore" : "noMore")", source: "Sync")
      return data.dataCount
    }

    // Overlap read and upload, so we maximize the use of limited background execution time.
    //
    // .read -> .upload
    //           .read  -> .upload
    //                      .read -> .upload
    //                                 (fin)

    // Both workout stream lanes reconcile the same staging root.
    let usesSharedWorklist = resource == .workoutStream && state.sampleQueryHistory
    if usesSharedWorklist {
      do {
        try await workoutStreamDrain.acquire()
      } catch {
        progressStore.recordSync(syncID, .cancelled)
        await syncEnded(success: false)
        return .skipped
      }
    }

    let (pipeline, pipelineScheduler) = AsyncStream<PipelineStage>.makeStream()
    pipelineScheduler.yield(.read())

    let uploadSemaphore = ParkingLot().semaphore
    let uploadFailed = ProtectedBox(value: false)

    let outcome = await withTaskGroup(of: Void.self, returning: SyncRunOutcome.self) { group in
      defer {
        if upload.failFast {
          group.cancelAll()
        }

        pipelineScheduler.finish()
      }

      for await stage in pipeline {
        switch stage {
        case let .read(uncommittedAnchors):
          _ = group.addTaskUnlessCancelled {
            let signpost = VitalLogger.Signpost.begin(name: "read", description: description)
            defer { signpost.end() }

            do {
              let (data, anchors, hasMore) = try await readStep(uncommittedAnchors: uncommittedAnchors)
              pipelineScheduler.yield(.upload(data, anchors, hasMore: hasMore))

            } catch is CancellationError {
              pipelineScheduler.yield(.cancelled)

            } catch is TimeoutError {
              pipelineScheduler.yield(.timedOut)

            } catch let error {
              pipelineScheduler.yield(.error(error))
            }
          }

        case let .upload(data, anchors, hasMore: hasMore):
          progressStore.recordSync(syncID, .readChunk)

          _ = group.addTaskUnlessCancelled { [syncID] in
            do {
              try await VitalLogger.Signpost
                .begin(name: "wait-for-outstanding-upload", description: description)
                .endWith {
                  try await uploadSemaphore.acquire()
                }

              defer { uploadSemaphore.release() }

              if upload.failFast {
                try Task.checkCancellation()
                if await uploadFailed.get() {
                  // The upload that failed reports its error to the pipeline.
                  return
                }
              }

              let signpost2 = VitalLogger.Signpost.begin(name: "upload", description: description)
              defer { signpost2.end() }

              let streamSync = resource == .workoutStream

              // Schedule an overlapping read for anchor-based resources. Workout stream
              // commits a FIFO worklist after upload, so it schedules the next read only
              // after upload success below.
              if hasMore && streamSync == false {
                pipelineScheduler.yield(.read(uncommittedAnchors: anchors))
              }

              let dataCount: Int
              do {
                dataCount = try await uploadStep(data: data, anchors: anchors, hasMore: hasMore)
              } catch {
                // A prefetched page must not commit past an upload that failed.
                if upload.failFast {
                  uploadFailed.set(value: true)
                }

                throw error
              }
              progressStore.recordSync(syncID, dataCount >= 0 ? .uploadedChunk : .noData, dataCount: dataCount)

              if hasMore && streamSync {
                pipelineScheduler.yield(.read())
              } else if !hasMore {
                pipelineScheduler.yield(.success)
              }

            } catch is CancellationError {
              pipelineScheduler.yield(.cancelled)

            } catch is TimeoutError {
              pipelineScheduler.yield(.timedOut)

            } catch let error {
              pipelineScheduler.yield(.error(error))
            }
          }

        case .cancelled:
          progressStore.recordSync(syncID, .cancelled)
          VitalLogger.healthKit.info("[\(description)] cancelled", source: "Sync")
          return .skipped

        case .timedOut:
          progressStore.recordSync(syncID, .timedOut)
          VitalLogger.healthKit.info("[\(description)] timedOut", source: "Sync")
          return .failed(TimeoutError())

        case let .error(error):
          progressStore.recordError(syncID, error, context: "ReadAndUpload")
          return .failed(error)

        case .success:
          do {
            if try plan.commit() {
              progressStore.recordSync(syncID, .completed)
            }
          } catch {
            progressStore.recordError(syncID, error, context: "Historical checkpoint")
            if error is CancellationError {
              return .skipped
            }

            return .failed(error)
          }

          VitalLogger.healthKit.info("[\(description)] completed", source: "Sync")
          return .completed
        }
      }

      return .skipped
    }

    if usesSharedWorklist {
      workoutStreamDrain.release()
    }

    await syncEnded(success: outcome.isCompleted)

    // The resource sync is complete. Release its serializer before any follow-up work so
    // a new delivery can read newly arrived samples while workout stream drains.
    _ = parkingLot.tryTo(.disable)
    holdsParkingLot = false

    guard
      Task.isCancelled == false,
      outcome.isCompleted
    else {
      return outcome
    }

    await mode.didEndSuccessfulSync(remappedResource, tags, state: state, configuration: configuration)
    return outcome
  }

  func beginHistoricalStage(
    _ backfillType: BackfillType,
    query: Range<Date>,
    idempotencyKey: UUID?
  ) async throws -> UUID? {
    // The backend opts in to historical progress by the x-vital-ios-sdk-version header.
    try await vitalClient.sdkStartHistoricalStage(
      UserSDKHistoricalStageBeginBody(
        rangeStart: query.lowerBound,
        rangeEnd: query.upperBound,
        backfillType: backfillType,
        idempotencyKey: idempotencyKey
      )
    )
  }

  func prioritizeSync(
    _ remappedResource: RemappedVitalResource,
    _ tags: Set<SyncContextTag>
  ) async throws -> Bool {
    if storage.historicalStageDone(for: remappedResource) {
      // Prioritization only affects historical stage.
      // If the resource is done with historical stage, it should not be subject to prioritization.
      return true
    }

    // Fresh connections opt in to windowed history when their state is loaded.
    let usesWindowedHistory = storage.getLocalSyncState()?.sampleQueryHistory ?? true
    if usesWindowedHistory {
      return true
    }

    let priority = remappedResource.wrapped.priority
    // Workout streams sync only when workouts are queued, so a user without workouts never
    // records one. Waiting on it would stall every lower-priority resource indefinitely.
    let prerequisites = VitalResource.all.filter { $0.priority < priority && $0 != .workoutStream }

    let state = try await authorizationState(store: self.store)
    let resourcesToCheck = state.activeResources
      .intersection(prerequisites.map(VitalHealthKitStore.remapResource))

    let syncProgress = SyncProgressStore.shared.get()

    // Can proceed only when all higher priority resources have finished their historical stage.
    // If resourcesToCheck is empty, this returns true, i.e., no waiting.
    return resourcesToCheck.allSatisfy { resource in
      if storage.historicalStageDone(for: resource) {
        return true
      }

      let backfillType = resource.wrapped.backfillType
      if let latestSync = syncProgress.backfillTypes[backfillType]?.syncs.last {
        // IF historical stage not done, but last status is not in progress (incl. deprioritized)
        // We will let it through.
        // This ensures overall forward progress if one particular resource is erroring or stuck
        // for unforseen issues.
        return !latestSync.lastStatus.isInProgress
      }

      return false
    }
  }

  func attemptPendingWorkoutStreamSync(_ tags: Set<SyncContextTag>) async {
    guard Task.isCancelled == false else {
      return
    }

    guard await workoutStreamWorklist.snapshot(lane: .rolling).isEmpty == false else {
      return
    }

    guard
      Task.isCancelled == false,
      AppStateTracker.shared.state.status != .terminating
    else {
      return
    }

    await sync(VitalHealthKitStore.remapResource(.workoutStream), tags)
  }
}

private enum PipelineStage {
  case read(uncommittedAnchors: [StoredAnchor] = [])
  case upload(ProcessedResourceData?, [StoredAnchor], hasMore: Bool)

  case error(Error)
  case success
  case cancelled
  case timedOut

  var description: String {
    switch self {
    case .read:
      return "read"
    case let .upload(_, _, hasMore):
      return "upload(\(hasMore ? "hasMore" : "noMore"))"
    case .error:
      return "error"
    case .cancelled:
      return "cancelled"
    case .timedOut:
      return "timedOut"
    case .success:
      return "success"
    }
  }
}

/// Resources whose sync was skipped before first unlock.
final class DeferredResources: @unchecked Sendable {
  private let lock = NSLock()
  private var resources: Set<RemappedVitalResource> = []

  func insert(_ resource: RemappedVitalResource) {
    lock.withLock {
      _ = resources.insert(resource)
    }
  }

  func drain() -> Set<RemappedVitalResource> {
    lock.withLock {
      let drained = resources
      resources = []
      return drained
    }
  }
}
