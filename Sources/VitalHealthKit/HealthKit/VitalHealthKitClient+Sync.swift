import Foundation
import Combine
import os.log
@_spi(VitalSDKInternals) import VitalCore

extension VitalHealthKitClient {
  func sync(_ remappedResource: RemappedVitalResource, _ tags: Set<SyncContextTag>) async {
    let progressStore = SyncProgressStore.shared
    let resource = remappedResource.wrapped
    var syncID = SyncProgress.SyncID(resource: resource, tags: tags)

    guard canStartSync(resource) else {
      return
    }

    if
      configuration.value?.mode.isAutomatic == true,
      !storage.historicalStageDone(for: remappedResource),
      resource != .profile
    {
      do {
        if let backfill = try storage.historicalBackfill(for: remappedResource) {
          syncID = SyncProgress.SyncID(
            resource: resource,
            tags: tags.union([.historicalStage]),
            start: backfill.logStart
          )
        }

        let state = try await getLocalSyncState()
        if state.sampleQueryHistory {
          if await resumeForegroundHistoricalSync(tags) {
            return
          }

          _ = try await syncHistoricalWindows(tags)
          return
        }
      } catch {
        progressStore.recordError(syncID, error, context: "Historical windows")
        return
      }
    }

    await perform(
      remappedResource,
      tags,
      mode: RollingSyncMode(client: self),
      syncID: syncID,
      progressStore: progressStore
    )
  }

  func run<Mode: SyncMode>(
    _ remappedResource: RemappedVitalResource,
    _ tags: Set<SyncContextTag>,
    mode: Mode
  ) async {
    let progressStore = SyncProgressStore.shared
    let resource = remappedResource.wrapped
    let syncID = mode.syncID(for: remappedResource, tags: tags)

    guard canStartSync(resource) else {
      return
    }

    await perform(remappedResource, tags, mode: mode, syncID: syncID, progressStore: progressStore)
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

  // Both sync and run build the sync ID and check for cancellation and pause before calling perform.
  private func perform<Mode: SyncMode>(
    _ remappedResource: RemappedVitalResource,
    _ tags: Set<SyncContextTag>,
    mode: Mode,
    syncID initialSyncID: SyncProgress.SyncID,
    progressStore: SyncProgressStore
  ) async {
    let progressReporter = SyncProgressReporter.shared
    let resource = remappedResource.wrapped
    let description = resource.logDescription
    var syncID = initialSyncID

    let parkingLot = self.syncSerializerLock.withLock {
      if let parkingLot = self.syncSerializer[remappedResource] {
        return parkingLot
      }

      let newLot = ParkingLot()
      self.syncSerializer[remappedResource] = newLot
      return newLot
    }

    // Use ParkingLot to ensure that — for each `RemappedVitalResource` — there can only be one
    // `sync()` call actually carrying out the sync work.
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
      return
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
      return
    }

    guard canProceed else {
      VitalLogger.healthKit.info("[\(description)] skipped (sync deprioritized)", source: "Sync")
      progressStore.recordSync(syncID, .deprioritized)
      return
    }

    guard Task.isCancelled == false else {
      VitalLogger.healthKit.info("[\(description)] skipped (cancelled)", source: "Sync")
      return
    }

    VitalLogger.healthKit.info("[\(description)] begin \(tags)", source: "Sync")

    guard let configuration = configuration.value else {
      VitalLogger.healthKit.info("[\(description)] configuration unavailable", source: "Sync")
      return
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
      return
    }

    guard Task.isCancelled == false else {
      progressStore.recordSync(syncID, .cancelled)
      await syncEnded(success: false)
      return
    }

    progressStore.recordSync(syncID, .started)
    progressReporter.syncBegin(syncID)

    guard let plan else {
      VitalLogger.healthKit.info("[\(description)] nothing to sync (empty daily range)", source: "Sync")
      progressStore.recordSync(syncID, .noData)
      _status.send(.nothingToSync(resource))
      await syncEnded(success: true)
      return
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
        timeZone: upload.timeZone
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

      let didPost: Bool
      if configuration.mode.isAutomatic {
        let emptySuffix = data.shouldSkipPost ? ",empty" : ""
        VitalLogger.healthKit.info("[\(description)] begin upload: \(instruction.stage)\(emptySuffix)", source: "Sync")

        // Tagged payloads use the user's timezone.
        try await vitalClient.post(
          data,
          upload.stage,
          .appleHealthKit,
          upload.timeZone ?? .current,
          upload.isFinal(hasMore),
          upload.chunk(hasMore)
        )
        didPost = true
      } else {
        VitalLogger.healthKit.info("[\(description)] upload skipped in manual mode", source: "Sync")
        didPost = false
      }

      if didPost {
        switch data {
        case let .summary(.workout(patch)) where resource == .workout && state.params.workoutStream:
          await WorkoutStreamWorklistStore.shared.enqueue(patch.workouts)

        case let .summary(.workoutStream(patch)) where resource == .workoutStream:
          await WorkoutStreamWorklistStore.shared.complete(patch.workouts.map(\.id))

        default:
          break
        }
      }

      // Save the anchor after a successful upload or manual read.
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

    let (pipeline, pipelineScheduler) = AsyncStream<PipelineStage>.makeStream()
    pipelineScheduler.yield(.read())

    let uploadSemaphore = ParkingLot().semaphore
    let uploadFailed = ProtectedBox(value: false)

    let success = await withTaskGroup(of: Void.self, returning: Bool.self) { group in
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
                  throw CancellationError()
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
          return false

        case .timedOut:
          progressStore.recordSync(syncID, .timedOut)
          VitalLogger.healthKit.info("[\(description)] timedOut", source: "Sync")
          return false

        case let .error(error):
          progressStore.recordError(syncID, error, context: "ReadAndUpload")
          return false

        case .success:
          do {
            if try plan.commit() {
              progressStore.recordSync(syncID, .completed)
            }
          } catch {
            progressStore.recordError(syncID, error, context: "Historical checkpoint")
            return false
          }

          VitalLogger.healthKit.info("[\(description)] completed", source: "Sync")
          return true
        }
      }

      return false
    }

    await syncEnded(success: success)

    // The resource sync is complete. Release its serializer before any follow-up work so
    // a new delivery can read newly arrived samples while workout stream drains.
    _ = parkingLot.tryTo(.disable)
    holdsParkingLot = false

    guard
      Task.isCancelled == false,
      success
    else {
      return
    }

    await mode.didEndSuccessfulSync(remappedResource, tags, state: state, configuration: configuration)
  }

  func beginHistoricalStage(
    _ resource: RemappedVitalResource,
    query: Range<Date>,
    state: LocalSyncState
  ) async throws {
    try await vitalClient.sdkStartHistoricalStage(
      UserSDKHistoricalStageBeginBody(
        rangeStart: query.lowerBound,
        rangeEnd: query.upperBound,
        backfillType: resource.wrapped.backfillType,
        supportsHistoricalProgress: state.sampleQueryHistory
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

    let priority = remappedResource.wrapped.priority
    let prerequisites = VitalResource.all.filter { $0.priority < priority }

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

    guard await WorkoutStreamWorklistStore.shared.snapshot().isEmpty == false else {
      return
    }

    guard
      Task.isCancelled == false,
      AppStateTracker.shared.state.status != .terminating
    else {
      return
    }

    await self.sync(RemappedVitalResource(wrapped: .workoutStream), tags)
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
