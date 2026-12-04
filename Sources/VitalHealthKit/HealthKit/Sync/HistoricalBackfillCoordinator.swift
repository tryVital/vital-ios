import Foundation
import HealthKit
import os.log
@_spi(VitalSDKInternals) import VitalCore

final class HistoricalBackfillCoordinator {
  unowned let client: VitalHealthKitClient

  private let historicalSerializer = ParkingLot()
  @MainActor private var foregroundHistoricalTask: TaskHandle?
  @MainActor private var historicalBackgroundDeadline: Task<Void, Never>?

  init(client: VitalHealthKitClient) {
    self.client = client
  }

  /// Checks whether a resource is eligible for windowed history using local routing conditions.
  func claims(_ resource: RemappedVitalResource) -> Bool {
    let client = self.client
    guard
      client.configuration.value?.mode.isAutomatic == true,
      !client.storage.historicalStageDone(for: resource),
      resource.wrapped != .profile
    else {
      return false
    }

    return true
  }

  /// Refreshes state and starts foreground history or runs windows inline for enabled resources.
  func nudge(_ tags: Set<SyncContextTag>) async throws {
    let state = try await client.getLocalSyncState()
    guard state.sampleQueryHistory else {
      return
    }

    if await resumeForegroundHistoricalSync(tags) {
      return
    }

    try await syncHistoricalWindows(tags)
  }

  /// Starts foreground history or updates the deadline for an existing worker after an app state change.
  @MainActor
  func appStateDidChange() {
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

      historicalBackgroundDeadline = Task { @MainActor [weak self] in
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
        self?.foregroundHistoricalTask?.cancel()
      }

    case .terminating:
      foregroundHistoricalTask?.cancel()

    case .launching:
      break
    }
  }

  /// Clears the foreground history state after the client cancels its current scope.
  @MainActor
  func reset() {
    historicalBackgroundDeadline?.cancel()
    historicalBackgroundDeadline = nil
    foregroundHistoricalTask = nil
  }

  /// Starts foreground history independently of short-lived HealthKit deliveries.
  @MainActor
  @discardableResult
  func resumeForegroundHistoricalSync(_ tags: Set<SyncContextTag>) -> Bool {
    let client = self.client
    guard
      AppStateTracker.shared.state.status == .foreground,
      client.configuration.value?.mode.isAutomatic == true,
      !client.pauseSynchronization,
      let state = client.storage.getLocalSyncState(),
      state.sampleQueryHistory
    else {
      return false
    }

    guard foregroundHistoricalTask == nil else {
      return true
    }

    var task: TaskHandle?
    task = client.scope.task { @MainActor in
      var wasCancelled = false
      defer {
        self.finishForegroundHistoricalSync(
          task,
          cancelled: Task.isCancelled || wasCancelled,
          tags: tags
        )
      }

      do {
        let authorization = try await authorizationState(store: client.store)

        let hasPendingHistory = authorization.activeResources.contains { resource in
          self.isHistoricalResource(resource, state: state) && !client.storage.historicalStageDone(for: resource)
        }
        guard hasPendingHistory else {
          return
        }

        await client.withUIKitBackgroundTask("vital-foreground-history") { @MainActor in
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
        client.history.finishForegroundHistoricalSync(task, cancelled: true, tags: tags)
      }
    }

    foregroundHistoricalTask = task
    return task != nil
  }

  @MainActor
  private func finishForegroundHistoricalSync(
    _ task: TaskHandle?,
    cancelled: Bool,
    tags: Set<SyncContextTag>
  ) {
    guard
      let task,
      foregroundHistoricalTask === task
    else {
      return
    }

    reset()

    // A foreground transition can arrive before a cancelled worker finishes unwinding.
    if cancelled {
      resumeForegroundHistoricalSync(tags)
    }
  }

  /// One scheduler owns all historical windows so older reads cannot overtake
  /// another resource's recent window or its dependent workout streams.
  @discardableResult
  func syncHistoricalWindows(_ tags: Set<SyncContextTag>) async throws -> Bool {
    let client = self.client
    let storage = client.storage

    while !historicalSerializer.tryTo(.enable) {
      try await historicalSerializer.parkIfNeeded()
    }

    defer { _ = historicalSerializer.tryTo(.disable) }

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

      let state = try await client.getLocalSyncState()
      guard
        client.configuration.value?.mode.isAutomatic == true,
        state.sampleQueryHistory
      else {
        return true
      }

      let authorization = try await authorizationState(store: client.store)
      let permissions = (grantedPermissions(from: authorization.askedPermissions) ?? []).sorted()
      let resources = authorization.activeResources.filter { isHistoricalResource($0, state: state) }

      for resource in resources {
        guard
          !failed.contains(resource),
          !storage.historicalStageDone(for: resource)
        else {
          continue
        }

        let historyResource = HistoricalBackfill.pullResource(for: resource.wrapped)
        let historyStart = state.historicalStartDate(for: historyResource)
        let historyEnd = state.historicalEndDate
        guard historyStart < historyEnd else {
          storage.clearHistoricalBackfill(for: resource)
          storage.markHistoricalStageDone(for: resource)

          let description = resource.wrapped.logDescription
          VitalLogger.healthKit.info(
            "[\(description)] empty historical range, continuing to daily sync",
            source: "Sync"
          )
          continue
        }

        let saved = try storage.historicalBackfill(for: resource)
        let zone: TimeZone
        if let saved, let savedZone = TimeZone(identifier: saved.timeZone) {
          zone = savedZone
        } else {
          zone = .current
        }

        guard let candidate = HistoricalBackfill.make(
          state: state,
          resource: historyResource,
          permissions: permissions,
          timeZone: zone
        ) else {
          excludeFailedResource(resource)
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
        return failed.isEmpty
      }

      // Enabled streams close out the shared workouts pull. See `HistoricalBackfill.pullResource(for:)`.
      let waitsForStreams = resource.wrapped == .workout
        && state.params.workoutStream
        && resources.contains(VitalHealthKitStore.remapResource(.workoutStream))
      let mode = HistoricalWindowMode(client: client, backfill: before, reportsProgress: !waitsForStreams)

      // A skipped window only retries its report, never its read.
      if let failure = before.skippedFailure {
        if try await !closeSkippedWindow(resource, failure: failure, mode: mode, tags: tags) {
          excludeFailedResource(resource)
        }

        continue
      }

      let outcome = await client.run(resource, tags, mode: mode)

      let after = try storage.historicalBackfill(for: resource)
      if
        let after,
        after.generation == before.generation,
        after.completed || after.windowEnd != before.windowEnd
      {
        continue
      }

      excludeFailedResource(resource)
      guard
        case let .failed(error) = outcome,
        var window = after,
        window.generation == before.generation
      else {
        continue
      }

      // The backend rejected our pull or key. This is transient:
      // the next window registers again with a new key.
      if requiresHistoricalRegistration(error) {
        try mode.forgetPullID(for: resource)
        continue
      }

      guard !Task.isCancelled, isIrrecoverableWindowFailure(error) else {
        continue
      }

      window.failedAttempts += 1
      if window.failedAttempts < 3 {
        try storage.setHistoricalBackfill(window, for: resource)
        continue
      }

      let syncID = mode.syncID(for: resource, tags: tags)
      let context = "Skipping historical window \(window.query) after three irrecoverable failures"
      let progressStore = SyncProgressStore.shared
      progressStore.recordError(syncID, error, context: context)
      progressStore.flush()

      let failure = windowFailure(error)
      window.skippedFailure = failure
      try storage.setHistoricalBackfill(window, for: resource)
      _ = try await closeSkippedWindow(resource, failure: failure, mode: mode, tags: tags)
    }
  }

  /// Sends the skipped window's `failed_window` report. Returns whether the window advanced.
  /// A failed report leaves the window skipped, to be reported again at the next opportunity.
  private func closeSkippedWindow(
    _ resource: RemappedVitalResource,
    failure: WindowFailure,
    mode: HistoricalWindowMode,
    tags: Set<SyncContextTag>
  ) async throws -> Bool {
    do {
      try await mode.closeSkippedWindow(resource, failure: failure)
      return true
    } catch is CancellationError {
      return false
    } catch {
      if requiresHistoricalRegistration(error) {
        try mode.forgetPullID(for: resource)
      }

      let syncID = mode.syncID(for: resource, tags: tags)
      SyncProgressStore.shared.recordError(syncID, error, context: "Reporting skipped historical window")
      return false
    }
  }

  /// Only irrecoverable failures (see `isIrrecoverableWindowFailure`) reach here,
  /// and the backend accepts only their `error_type` values.
  private func windowFailure(_ error: Error) -> WindowFailure {
    let errorType: String
    if let error = error as? NetworkError {
      errorType = "http_\(error.statusCode)"
    } else if error is EncodingError {
      errorType = "encoding"
    } else {
      errorType = "healthkit_invalid_argument"
    }

    return WindowFailure(errorType: errorType, errorDetails: String(describing: error))
  }

  private func requiresHistoricalRegistration(_ error: Error) -> Bool {
    guard
      let error = error as? NetworkError,
      error.statusCode == 409,
      let payload = error.payload,
      let response = try? JSONDecoder().decode(HistoricalConflictResponse.self, from: payload)
    else {
      return false
    }

    switch response.errorType {
    case "historical_pull_superseded", "historical_stage_not_registered", "idempotency_key_conflicted":
      return true
    default:
      return false
    }
  }

  /// Only failures that fail the same way on every retry of this window count toward skipping it.
  ///
  /// Everything else, e.g. a locked device, HealthKit errors, offline, auth, or server errors,
  /// is recoverable: the pass moves on and the window is retried at the next opportunity,
  /// however long that takes.
  private func isIrrecoverableWindowFailure(_ error: Error) -> Bool {
    // The payload for this window cannot be encoded.
    if error is EncodingError {
      return true
    }

    // HealthKit rejects this window's query itself.
    if let error = error as? HKError {
      return error.code == .errorInvalidArgument
    }

    // The backend rejects this window's payload.
    if let error = error as? NetworkError {
      switch error.statusCode {
      case 400, 413, 422:
        return true
      default:
        return false
      }
    }

    return false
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

private struct HistoricalConflictResponse: Decodable {
  let errorType: String?

  enum CodingKeys: String, CodingKey {
    case errorType = "error_type"
  }
}
