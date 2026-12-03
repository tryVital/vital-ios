import Foundation
import HealthKit
import os.log
@_spi(VitalSDKInternals) import VitalCore

extension VitalHealthKitClient {
  @MainActor
  func updateForegroundHistoricalSync() {
    switch AppStateTracker.shared.state.status {
    case .foreground:
      historicalBackgroundDeadline?.cancel()
      historicalBackgroundDeadline = nil
      resumeForegroundHistoricalSync([.foreground])

    case .background:
      guard
        foregroundHistoricalTask != nil,
        historicalBackgroundDeadline == nil
      else {
        return
      }

      historicalBackgroundDeadline = Task { @MainActor in
        let delay = UInt64(backgroundSyncBudget * Double(NSEC_PER_SEC))
        do {
          try await Task.sleep(nanoseconds: delay)
        } catch {
          return
        }

        guard
          !Task.isCancelled,
          AppStateTracker.shared.state.status == .background
        else {
          return
        }

        VitalLogger.healthKit.info("cancelled at background deadline", source: "ForegroundHistory")
        foregroundHistoricalTask?.cancel()
      }

    case .terminating:
      foregroundHistoricalTask?.cancel()

    case .launching:
      break
    }
  }

  /// The client owns foreground history independently of short-lived HealthKit deliveries.
  @MainActor
  @discardableResult
  func resumeForegroundHistoricalSync(_ tags: Set<SyncContextTag>) -> Bool {
    guard
      AppStateTracker.shared.state.status == .foreground,
      configuration.value?.mode.isAutomatic == true,
      !pauseSynchronization,
      let state = storage.getLocalSyncState(),
      state.sampleQueryHistory
    else {
      return false
    }

    guard foregroundHistoricalTask == nil else {
      return true
    }

    var task: TaskHandle?
    task = scope.task { @MainActor in
      var wasCancelled = false
      defer {
        self.finishForegroundHistoricalSync(task, cancelled: Task.isCancelled || wasCancelled, tags: tags)
      }

      do {
        let authorization = try await authorizationState(store: self.store)

        let hasPendingHistory = authorization.activeResources.contains { resource in
          self.isHistoricalResource(resource, state: state) && !self.storage.historicalStageDone(for: resource)
        }
        guard hasPendingHistory else {
          return
        }

        await self.withUIKitBackgroundTask("vital-foreground-history") { @MainActor in
          defer { wasCancelled = Task.isCancelled }

          do {
            try await self.syncHistoricalWindows(tags)
          } catch is CancellationError {
            VitalLogger.healthKit.info("cancelled", source: "ForegroundHistory")
          } catch {
            VitalLogger.healthKit.error("\(error)", source: "ForegroundHistory")
          }
        }
      } catch {
        VitalLogger.healthKit.error("\(error)", source: "ForegroundHistory")
      }
    } onCancel: {
      Task { @MainActor in
        self.finishForegroundHistoricalSync(task, cancelled: true, tags: tags)
      }
    }

    foregroundHistoricalTask = task
    return task != nil
  }

  @MainActor
  private func finishForegroundHistoricalSync(_ task: TaskHandle?, cancelled: Bool, tags: Set<SyncContextTag>) {
    guard
      let task,
      foregroundHistoricalTask === task
    else {
      return
    }

    historicalBackgroundDeadline?.cancel()
    historicalBackgroundDeadline = nil
    foregroundHistoricalTask = nil

    // A foreground transition can arrive before a cancelled worker finishes unwinding.
    if cancelled {
      resumeForegroundHistoricalSync(tags)
    }
  }

  /// One scheduler owns all historical windows so older reads cannot overtake
  /// another resource's recent window or its dependent workout streams.
  @discardableResult
  func syncHistoricalWindows(_ tags: Set<SyncContextTag>) async throws -> Bool {
    while !historicalSerializer.tryTo(.enable) {
      try await historicalSerializer.parkIfNeeded()
    }

    var holdsSerializer = true
    defer {
      if holdsSerializer {
        _ = historicalSerializer.tryTo(.disable)
      }
    }

    var failed = Set<RemappedVitalResource>()
    func excludeFailedResource(_ resource: RemappedVitalResource) {
      failed.insert(resource)

      // Summaries and enabled streams share a window's completion milestone.
      if resource.wrapped == .workout || resource.wrapped == .workoutStream {
        failed.insert(VitalHealthKitStore.remapResource(.workout))
        failed.insert(VitalHealthKitStore.remapResource(.workoutStream))
      }
    }

    while true {
      try Task.checkCancellation()

      let state = try await getLocalSyncState()
      guard
        configuration.value?.mode.isAutomatic == true,
        state.sampleQueryHistory
      else {
        return true
      }

      let authorization = try await authorizationState(store: store)
      let permissions = (grantedPermissions(from: authorization.askedPermissions) ?? []).sorted()
      let resources = authorization.activeResources.filter { isHistoricalResource($0, state: state) }

      for resource in resources {
        guard
          !failed.contains(resource),
          !storage.historicalStageDone(for: resource)
        else {
          continue
        }

        let saved = try storage.historicalBackfill(for: resource)
        let zone: TimeZone
        if let saved, let savedZone = TimeZone(identifier: saved.timeZone) {
          zone = savedZone
        } else {
          zone = .current
        }

        // Workout streams use the same historical range as workout summaries.
        let historyResource = resource.wrapped == .workoutStream ? .workout : resource.wrapped
        guard let candidate = HistoricalBackfill.make(
          state: state,
          resource: historyResource,
          permissions: permissions,
          timeZone: zone
        ) else {
          storage.clearHistoricalBackfill(for: resource)
          excludeFailedResource(resource)

          let syncID = SyncProgress.SyncID(
            resource: resource.wrapped,
            tags: tags.union([.historicalStage]),
            start: saved?.logStart ?? Date()
          )
          let error = VitalHealthKitClientError.invalidInterval(
            state.historicalStartDate(for: resource.wrapped),
            state.historicalEndDate,
            context: "Historical windows"
          )
          SyncProgressStore.shared.recordError(syncID, error, context: "Historical windows")
          continue
        }

        if saved?.completed == true {
          storage.markHistoricalStageDone(for: resource)
        } else if needsNewHistoricalDomain(saved, candidate: candidate) {
          // Save the domain first so an interrupted reset repeats the window.
          try storage.setHistoricalBackfill(candidate, for: resource)
          storage.clearHistoricalCursors(for: resource)
        }
      }

      let pending = try resources.compactMap { resource -> PendingHistoricalWindow? in
        guard
          !failed.contains(resource),
          !storage.historicalStageDone(for: resource),
          let backfill = try storage.historicalBackfill(for: resource),
          !backfill.completed
        else {
          return nil
        }

        return (resource, backfill)
      }

      guard let (resource, before) = pending.sorted(by: historicalWindowPrecedes).first else {
        // Release before ordinary sync because workout uploads can start stream sync.
        _ = historicalSerializer.tryTo(.disable)
        holdsSerializer = false

        for resource in resources {
          guard
            !failed.contains(resource),
            storage.historicalStageDone(for: resource)
          else {
            continue
          }

          await sync(resource, tags)
        }

        return failed.isEmpty
      }

      let waitsForStreams = resource.wrapped == .workout
        && state.params.workoutStream
        && resources.contains(VitalHealthKitStore.remapResource(.workoutStream))
      let mode = HistoricalWindowMode(client: self, backfill: before, reportsProgress: !waitsForStreams)
      await run(resource, tags, mode: mode)

      guard
        let after = try storage.historicalBackfill(for: resource),
        after.completed || after.windowEnd != before.windowEnd
      else {
        excludeFailedResource(resource)
        continue
      }
    }
  }

  private func isHistoricalResource(_ resource: RemappedVitalResource, state: LocalSyncState) -> Bool {
    switch resource.wrapped {
    case .profile:
      return false
    case .workoutStream:
      return state.params.workoutStream
    default:
      return true
    }
  }

  private func needsNewHistoricalDomain(_ saved: HistoricalBackfill?, candidate: HistoricalBackfill) -> Bool {
    guard let saved else {
      return true
    }

    return saved.permissions != candidate.permissions
      || saved.historyStart != candidate.historyStart
      || saved.historyEnd != candidate.historyEnd
  }

  private typealias PendingHistoricalWindow = (resource: RemappedVitalResource, backfill: HistoricalBackfill)

  private func historicalWindowPrecedes(_ lhs: PendingHistoricalWindow, _ rhs: PendingHistoricalWindow) -> Bool {
    if lhs.backfill.windowEnd != rhs.backfill.windowEnd {
      return lhs.backfill.windowEnd > rhs.backfill.windowEnd
    }

    return lhs.resource.wrapped.priority < rhs.resource.wrapped.priority
  }
}
