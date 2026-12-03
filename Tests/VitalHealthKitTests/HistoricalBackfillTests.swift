import XCTest
import HealthKit
@_spi(VitalSDKInternals) @testable import VitalHealthKit
@_spi(VitalSDKInternals) @testable import VitalCore

final class HistoricalBackfillTests: XCTestCase {
  // Foreground tests observe storage while the independent worker writes checkpoints.
  func concurrentStorage() -> VitalHealthKitStorage {
    let backing = VitalBackStorage.debug
    let lock = NSLock()
    return VitalHealthKitStorage(storage: .init(
      isConnectedSourceStored: { id, provider in lock.withLock { backing.isConnectedSourceStored(id, provider) } },
      storeConnectedSource: { id, provider in lock.withLock { backing.storeConnectedSource(id, provider) } },
      flagResource: { resource in lock.withLock { backing.flagResource(resource) } },
      isResourceFlagged: { resource in lock.withLock { backing.isResourceFlagged(resource) } },
      store: { data, key in lock.withLock { backing.store(data, key) } },
      read: { key in lock.withLock { backing.read(key) } },
      storeDouble: { value, key in lock.withLock { backing.storeDouble(value, key) } },
      readDouble: { key in lock.withLock { backing.readDouble(key) } },
      storeDate: { value, key in lock.withLock { backing.storeDate(value, key) } },
      readDate: { key in lock.withLock { backing.readDate(key) } },
      remove: { key in lock.withLock { backing.remove(key) } },
      clean: { lock.withLock { backing.clean() } },
      dump: { lock.withLock { backing.dump() } }
    ))
  }

  @MainActor
  func waitUntil(timeout: TimeInterval = 5, _ condition: @escaping () -> Bool) async {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() && Date() < deadline {
      try? await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertTrue(condition())
  }

  func state(
    days: Int = 90,
    modern: Bool = true,
    expiresAt: Date = .distantFuture,
    ingestionStart: Date = .distantPast,
    ingestionEnd: Date? = nil,
    teamDataPullPreferences: TeamDataPullPreferences? = nil
  ) -> LocalSyncState {
    let end = ISO8601DateFormatter().date(from: "2026-11-27T12:00:00Z")!
    var state = LocalSyncState(status: .active, historicalStageAnchor: end, defaultDaysToBackfill: days,
      teamDataPullPreferences: teamDataPullPreferences, ingestionStart: ingestionStart, ingestionEnd: ingestionEnd,
      perDeviceActivityTS: false, expiresAt: expiresAt, reportingInterval: nil,
      params: .default)
    state.sampleQueryHistory = modern
    return state
  }

  func testWindowsCoverFrozenHistoryWithoutGaps() throws {
    let local = state()
    var window = try XCTUnwrap(HistoricalBackfill.make(state: local, resource: .vitals(.heartRate), permissions: [], timeZone: TimeZone(secondsFromGMT: 0)!))
    let first = window
    XCTAssertEqual(window.chunk(isLastBatch: true)?.startDate, "2026-10-29")
    XCTAssertEqual(window.chunk(isLastBatch: true)?.endDate, "2026-11-27")
    var previous = window.windowEnd
    var count = 0
    while !window.completed {
      XCTAssertEqual(window.windowEnd, previous)
      XCTAssertLessThan(window.windowStart, window.windowEnd)
      previous = window.windowStart
      window.advance()
      count += 1
    }
    XCTAssertEqual(previous, local.historicalStartDate(for: .vitals(.heartRate)))
    XCTAssertEqual(count, 4)
    XCTAssertNotEqual(first.windowEnd, window.windowEnd)
  }

  func testShortHistoriesCompleteWithoutProgressAndLegacyKeepsMode() throws {
    for days in [7, 30] {
      let window = try XCTUnwrap(HistoricalBackfill.make(state: state(days: days), resource: .body, permissions: []))
      XCTAssertNil(window.chunk(isLastBatch: true))
    }
    XCTAssertNil(HistoricalBackfill.make(state: state(modern: false), resource: .body, permissions: []))
    let encoder = JSONEncoder()
    let old = try JSONSerialization.jsonObject(with: encoder.encode(state())) as! [String: Any]
    var legacy = old
    legacy.removeValue(forKey: "sampleQueryHistory")
    XCTAssertFalse(try JSONDecoder().decode(LocalSyncState.self, from: JSONSerialization.data(withJSONObject: legacy)).sampleQueryHistory)
  }

  func testWindowCheckpointsAreSeparateFromDailyAndNextWindowAfterRestart() throws {
    let backing = VitalBackStorage.debug
    let storage = VitalHealthKitStorage(storage: backing)
    let resource = VitalHealthKitStore.remapResource(.vitals(.heartRate))
    var window = try XCTUnwrap(HistoricalBackfill.make(state: state(), resource: resource.wrapped, permissions: []))
    let key = HKQuantityType.quantityType(forIdentifier: .heartRate)!.identifier
    try storage.setHistoricalBackfill(window, for: resource)
    storage.historicalStorage(for: resource, backfill: window).store(entity: StoredAnchor(key: key, anchor: nil, date: window.windowStart, vitalAnchors: [VitalAnchor(id: UUID().uuidString)]))
    XCTAssertNil(storage.read(key: key))
    XCTAssertNotNil(storage.historicalStorage(for: resource, backfill: window).read(key: key))
    window.advance()
    try storage.setHistoricalBackfill(window, for: resource)
    let restarted = VitalHealthKitStorage(storage: backing)
    let saved = try XCTUnwrap(restarted.historicalBackfill(for: resource))
    XCTAssertNil(restarted.historicalStorage(for: resource, backfill: saved).read(key: key))
    XCTAssertFalse(storage.historicalStageDone(for: resource))
  }

  func testSchedulerRebuildsCorruptBackfillAndContinuesOtherResources() async throws {
    let backing = VitalBackStorage.debug
    let storage = VitalHealthKitStorage(storage: backing)
    let local = state()
    try storage.setLocalSyncState(local)

    let resource = VitalHealthKitStore.remapResource(.body)
    let original = try XCTUnwrap(HistoricalBackfill.make(state: local, resource: .body, permissions: []))
    let oldWindowStorage = storage.historicalStorage(for: resource, backfill: original)
    let cursor = StoredAnchor(key: "page", anchor: nil, date: original.windowStart, vitalAnchors: nil)
    oldWindowStorage.store(entity: cursor)
    XCTAssertNotNil(oldWindowStorage.read(key: "page"))
    backing.store(Data("{}".utf8), "history-state/\(resource.wrapped.backfillType.rawValue)")

    var store = VitalHealthKitStore.debug
    store.authorizationState = { _ in ([.body: true, .vitals(.heartRate): true], [:], []) }
    var bodyWindows: [Range<Date>] = []
    store.readResource = { resource, instruction, _, _ in
      if
        resource.wrapped == .body,
        instruction.stage == .historical
      {
        bodyWindows.append(instruction.query)
      }

      return (nil, [])
    }
    var backend = VitalClientProtocol.debug
    backend.sdkStartHistoricalStage = { _ in }
    let client = VitalHealthKitClient(
      configuration: .init(value: .init()),
      store: store,
      storage: storage,
      vitalClient: backend
    )

    let completed = try await client.history.syncHistoricalWindows([], handOff: client.dailyHandOff)
    XCTAssertTrue(completed)
    let recovered = try XCTUnwrap(storage.historicalBackfill(for: resource))
    XCTAssertNotEqual(recovered.generation, original.generation)
    XCTAssertEqual(bodyWindows.first, original.query)
    XCTAssertNil(oldWindowStorage.read(key: "page"))
    XCTAssertTrue(recovered.completed)
    XCTAssertTrue(storage.historicalStageDone(for: VitalHealthKitStore.remapResource(.vitals(.heartRate))))
  }

  func testSchedulingRecentAcrossResourcesBeforeOlderAndOneHistoricalLog() async throws {
    let storage = VitalHealthKitStorage(storage: .debug)
    let local = state()
    try storage.setLocalSyncState(local)
    var store = VitalHealthKitStore.debug
    store.authorizationState = { _ in ([.body: true, .vitals(.heartRate): true], [:], []) }
    var windows: [(VitalResource, Range<Date>)] = []
    store.readResource = { resource, instruction, _, _ in
      if instruction.stage == .historical {
        windows.append((resource.wrapped, instruction.query))
      }
      return resource.wrapped == .body ? (nil, []) : (.timeSeries(.heartRate([])), [])
    }
    var backend = VitalClientProtocol.debug
    var uploads: [(Bool, SDKHistoricalChunk?)] = []
    backend.post = { _, _, _, _, final, metadata in uploads.append((final, metadata)) }
    var registrations: [UserSDKHistoricalStageBeginBody] = []
    backend.sdkStartHistoricalStage = { body in
      XCTAssertTrue(body.supportsHistoricalProgress)
      XCTAssertFalse(windows.contains { $0.0.backfillType == body.backfillType })
      registrations.append(body)
    }
    let client = VitalHealthKitClient(configuration: .init(value: .init()), store: store, storage: storage, vitalClient: backend)
    let completed = try await client.history.syncHistoricalWindows([], handOff: client.dailyHandOff)
    XCTAssertTrue(completed)
    XCTAssertEqual(windows.prefix(2).map { $0.1.upperBound }, [local.historicalEndDate, local.historicalEndDate])
    XCTAssertEqual(Set(windows.prefix(2).map { $0.0 }).count, 2)
    XCTAssertEqual(uploads.filter { $0.1?.isLastBatch == true }.count, 2)
    XCTAssertEqual(uploads.filter { $0.0 }.count, 2)
    for resource in [VitalResource.body, .vitals(.heartRate)] {
      let saved = try XCTUnwrap(storage.historicalBackfill(for: VitalHealthKitStore.remapResource(resource)))
      XCTAssertGreaterThan(windows.filter { $0.0 == resource }.count, 1)
      let resourceRegistrations = registrations.filter { $0.backfillType == resource.backfillType }
      XCTAssertEqual(resourceRegistrations.count, 1)
      let registration = try XCTUnwrap(resourceRegistrations.first)
      XCTAssertEqual(registration.rangeStart, saved.historyStart)
      XCTAssertEqual(registration.rangeEnd, saved.historyEnd)

      let logs = SyncProgressStore.shared.get().backfillTypes[resource.backfillType]?.syncs.filter { $0.start == saved.logStart }
      XCTAssertEqual(logs?.count, 1)
      XCTAssertEqual(logs?.first?.lastStatus, .completed)
    }
  }

  func testWorkoutStreamRegistersWorkoutBackfillRange() async throws {
    let overrides = """
    {
      "historicalDaysToPull": 90,
      "backfillTypeOverrides": {
        "workouts": { "historicalDaysToPull": 60 },
        "workout_stream": { "historicalDaysToPull": 7 }
      }
    }
    """
    let preferences = try JSONDecoder().decode(TeamDataPullPreferences.self, from: Data(overrides.utf8))
    let local = state(teamDataPullPreferences: preferences)
    let expectedStart = local.historicalStartDate(for: .workout)
    XCTAssertNotEqual(expectedStart, local.historicalStartDate(for: .workoutStream))

    let storage = VitalHealthKitStorage(storage: .debug)
    try storage.setLocalSyncState(local)
    var store = VitalHealthKitStore.debug
    store.authorizationState = { _ in ([.workoutStream: true], [:], []) }
    store.readResource = { _, _, _, _ in (nil, []) }
    var backend = VitalClientProtocol.debug
    var registrations: [UserSDKHistoricalStageBeginBody] = []
    backend.sdkStartHistoricalStage = { registrations.append($0) }
    let client = VitalHealthKitClient(
      configuration: .init(value: .init()),
      store: store,
      storage: storage,
      vitalClient: backend
    )
    let completed = try await client.history.syncHistoricalWindows([], handOff: client.dailyHandOff)
    XCTAssertTrue(completed)
    XCTAssertEqual(registrations.count, 1)
    let registration = try XCTUnwrap(registrations.first)
    XCTAssertEqual(registration.backfillType, VitalResource.workoutStream.backfillType)
    XCTAssertEqual(registration.rangeStart, expectedStart)
    XCTAssertEqual(registration.rangeEnd, local.historicalEndDate)
  }

  func testUploadFailureDoesNotAdvanceCursorOrCompleteHistory() async throws {
    let storage = VitalHealthKitStorage(storage: .debug)
    try storage.setLocalSyncState(state())
    var store = VitalHealthKitStore.debug
    store.authorizationState = { _ in ([.body: true], [:], []) }
    store.readResource = { _, _, _, _ in (nil, []) }
    var backend = VitalClientProtocol.debug
    var fail = true
    backend.post = { _, _, _, _, _, _ in if fail { throw URLError(.networkConnectionLost) } }
    backend.sdkStartHistoricalStage = { body in XCTAssertTrue(body.supportsHistoricalProgress) }
    let client = VitalHealthKitClient(configuration: .init(value: .init()), store: store, storage: storage, vitalClient: backend)
    let failed = try await client.history.syncHistoricalWindows([], handOff: client.dailyHandOff)
    XCTAssertFalse(failed)
    let resource = VitalHealthKitStore.remapResource(.body)
    let saved = try XCTUnwrap(storage.historicalBackfill(for: resource))
    XCTAssertEqual(saved.windowEnd, saved.historyEnd)
    XCTAssertFalse(storage.historicalStageDone(for: resource))
    fail = false
    let retried = try await client.history.syncHistoricalWindows([], handOff: client.dailyHandOff)
    XCTAssertTrue(retried)
    XCTAssertTrue(storage.historicalStageDone(for: resource))
  }
  func testWorkoutMilestonesWaitForEnabledStreams() async throws {
    let storage = VitalHealthKitStorage(storage: .debug)
    try storage.setLocalSyncState(state())
    var store = VitalHealthKitStore.debug
    store.authorizationState = { _ in ([.workout: true, .workoutStream: true], [:], []) }
    var failStream = true
    store.readResource = { resource, _, _, _ in
      if resource.wrapped == .workoutStream && failStream { throw URLError(.networkConnectionLost) }
      return resource.wrapped == .workout ? (.summary(.workout(WorkoutPatch(workouts: []))), []) : (nil, [])
    }
    var backend = VitalClientProtocol.debug
    var uploads: [(Bool, Bool)] = []
    backend.post = { _, _, _, _, final, metadata in uploads.append((final, metadata?.isLastBatch == true)) }
    backend.sdkStartHistoricalStage = { body in XCTAssertTrue(body.supportsHistoricalProgress) }
    let client = VitalHealthKitClient(configuration: .init(value: .init()), store: store, storage: storage, vitalClient: backend)
    let failed = try await client.history.syncHistoricalWindows([], handOff: client.dailyHandOff)
    XCTAssertFalse(failed)
    XCTAssertEqual(uploads.count, 1)
    XCTAssertFalse(uploads[0].0)
    XCTAssertFalse(uploads[0].1)
    failStream = false
    let retried = try await client.history.syncHistoricalWindows([], handOff: client.dailyHandOff)
    XCTAssertTrue(retried)
    XCTAssertEqual(uploads.filter { $0.0 }.count, 1)
    XCTAssertEqual(uploads.filter { $0.1 }.count, 1)
  }

  func testPrefetchedPageCannotCommitPastFailedUpload() async throws {
    let storage = VitalHealthKitStorage(storage: .debug)
    try storage.setLocalSyncState(state())
    var store = VitalHealthKitStore.debug
    store.authorizationState = { _ in ([.body: true], [:], []) }
    store.readResource = { _, _, cursor, _ in
      let first = cursor.read(key: "page") == nil
      return (nil, [StoredAnchor(key: "page", anchor: nil, date: Date(timeIntervalSince1970: first ? 1 : 2), vitalAnchors: nil, hasMore: first)])
    }
    var backend = VitalClientProtocol.debug
    var attempts = 0
    backend.post = { _, _, _, _, _, _ in
      attempts += 1
      try await Task.sleep(nanoseconds: 10_000_000)
      throw URLError(.networkConnectionLost)
    }
    backend.sdkStartHistoricalStage = { body in XCTAssertTrue(body.supportsHistoricalProgress) }
    let client = VitalHealthKitClient(configuration: .init(value: .init()), store: store, storage: storage, vitalClient: backend)
    let result = try await client.history.syncHistoricalWindows([], handOff: client.dailyHandOff)
    XCTAssertFalse(result)
    XCTAssertEqual(attempts, 1)
    let resource = VitalHealthKitStore.remapResource(.body)
    let saved = try XCTUnwrap(storage.historicalBackfill(for: resource))
    XCTAssertNil(storage.historicalStorage(for: resource, backfill: saved).read(key: "page"))
    XCTAssertEqual(saved.windowEnd, saved.historyEnd)
  }

  func testFreshSyncSelectsSnapshotHistoryWithoutBackendIdentityAndPreservesExistingMode() async throws {
    for existing in [nil, false, true] as [Bool?] {
      let storage = VitalHealthKitStorage(storage: .debug)
      if let existing { try storage.setLocalSyncState(state(modern: existing)) }
      var backend = VitalClientProtocol.debug
      backend.sdkStateSync = { _ in
        try JSONDecoder().decode(UserSDKSyncStateResponse.self, from: Data("{\"status\":\"active\"}".utf8))
      }
      let client = VitalHealthKitClient(configuration: .init(value: .init()), store: .debug, storage: storage, vitalClient: backend)
      let refreshed = try await client.getLocalSyncState(forceRemoteCheck: true)
      XCTAssertEqual(refreshed.sampleQueryHistory, existing ?? true)
    }
  }

  func testSuccessfulHistoryStartsBoundedDailyHandoff() async throws {
    for days in [3, 7, 90] {
      let storage = VitalHealthKitStorage(storage: .debug)
      let local = state(days: days)
      try storage.setLocalSyncState(local)
      var store = VitalHealthKitStore.debug
      store.authorizationState = { _ in ([.body: true], [:], []) }
      var daily: [Range<Date>] = []
      store.readResource = { _, instruction, _, _ in
        if instruction.stage == .daily { daily.append(instruction.query) }
        return (nil, [])
      }
      var backend = VitalClientProtocol.debug
      backend.sdkStartHistoricalStage = { body in XCTAssertTrue(body.supportsHistoricalProgress) }
      let client = VitalHealthKitClient(configuration: .init(value: .init()), store: store, storage: storage, vitalClient: backend)
      let completed = try await client.history.syncHistoricalWindows([], handOff: client.dailyHandOff)
      XCTAssertTrue(completed)
      XCTAssertEqual(daily.count, 1)
      let cutoff = max(local.historicalStartDate(for: .body), Date.dateAgo(local.historicalStageAnchor, days: 7))
      XCTAssertEqual(daily.first?.lowerBound, cutoff)
      await client.sync(VitalHealthKitStore.remapResource(.body), [])
      XCTAssertEqual(daily.count, 2)
      XCTAssertEqual(daily.last?.lowerBound, cutoff)
      try storage.setLocalSyncState(state(days: days, ingestionEnd: cutoff.addingTimeInterval(-1)))
      await client.sync(VitalHealthKitStore.remapResource(.body), [])
      XCTAssertEqual(daily.count, 2)
    }
  }

  func testIngestionEndAtOrBeforeDailyCutoffSkipsReadsAfterHistory() async throws {
    let cutoff = Date.dateAgo(state().historicalStageAnchor, days: 7)
    for offset: TimeInterval in [-1, 0, 1] {
      let storage = VitalHealthKitStorage(storage: .debug)
      let end = cutoff.addingTimeInterval(offset)
      try storage.setLocalSyncState(state(ingestionEnd: end))
      let resource = VitalHealthKitStore.remapResource(.body)
      var daily: [Range<Date>] = []
      var store = VitalHealthKitStore.debug
      store.authorizationState = { _ in ([.body: true], [:], []) }
      store.readResource = { _, instruction, _, _ in
        if instruction.stage == .daily {
          daily.append(instruction.query)
          XCTAssertEqual(instruction.query.lowerBound, cutoff)
          XCTAssertEqual(instruction.query.upperBound, end)
        }
        return (nil, [])
      }
      var finalMarkers = 0
      var backend = VitalClientProtocol.debug
      backend.sdkStartHistoricalStage = { _ in }
      backend.post = { _, stage, _, _, final, _ in
        if case let .historical(start, actualEnd) = stage {
          XCTAssertEqual(start, storage.getLocalSyncState()!.historicalStartDate(for: .body))
          XCTAssertEqual(actualEnd, end)
        } else {
          XCTFail("Expected a historical upload")
        }
        if final { finalMarkers += 1 }
      }
      let client = VitalHealthKitClient(configuration: .init(value: .init()), store: store, storage: storage, vitalClient: backend)
      let completed = try await client.history.syncHistoricalWindows([], handOff: client.dailyHandOff)
      XCTAssertTrue(completed)
      XCTAssertTrue(storage.historicalStageDone(for: resource))
      XCTAssertEqual(finalMarkers, 1)
      XCTAssertEqual(daily.count, offset > 0 ? 1 : 0)
      XCTAssertEqual(SyncProgressStore.shared.get().backfillTypes[resource.wrapped.backfillType]?.latestSync?.lastStatus,
        offset > 0 ? .completed : .noData)
    }
  }

  func testStageRegistrationFailureStaysInHistoricalLogOnRetry() async throws {
    let storage = VitalHealthKitStorage(storage: .debug)
    try storage.setLocalSyncState(state())
    var store = VitalHealthKitStore.debug
    store.authorizationState = { _ in ([.body: true], [:], []) }
    store.readResource = { _, _, _, _ in (nil, []) }
    var fail = true
    var backend = VitalClientProtocol.debug
    backend.sdkStartHistoricalStage = { _ in if fail { throw URLError(.networkConnectionLost) } }
    let client = VitalHealthKitClient(configuration: .init(value: .init()), store: store, storage: storage, vitalClient: backend)
    let failed = try await client.history.syncHistoricalWindows([], handOff: client.dailyHandOff)
    XCTAssertFalse(failed)
    let saved = try XCTUnwrap(storage.historicalBackfill(for: VitalHealthKitStore.remapResource(.body)))
    fail = false
    let retried = try await client.history.syncHistoricalWindows([], handOff: client.dailyHandOff)
    XCTAssertTrue(retried)
    let logs = SyncProgressStore.shared.get().backfillTypes[VitalResource.body.backfillType]?.syncs.filter { $0.start == saved.logStart }
    XCTAssertEqual(logs?.count, 1)
    XCTAssertTrue(logs?.first?.statuses.contains(where: { $0.type == .error }) == true)
    XCTAssertEqual(logs?.first?.lastStatus, .completed)
  }

  func testExpiredStateFailureStaysInExistingHistoricalLog() async throws {
    let storage = VitalHealthKitStorage(storage: .debug)
    let original = state()
    try storage.setLocalSyncState(original)
    var store = VitalHealthKitStore.debug
    store.authorizationState = { _ in ([.body: true], [:], []) }
    store.readResource = { _, _, _, _ in (nil, []) }
    var failUpload = true
    var backend = VitalClientProtocol.debug
    backend.sdkStartHistoricalStage = { body in XCTAssertTrue(body.supportsHistoricalProgress) }
    backend.post = { _, _, _, _, _, _ in if failUpload { throw URLError(.networkConnectionLost) } }
    backend.sdkStateSync = { _ in throw URLError(.networkConnectionLost) }
    let client = VitalHealthKitClient(configuration: .init(value: .init()), store: store, storage: storage, vitalClient: backend)
    let first = try await client.history.syncHistoricalWindows([], handOff: client.dailyHandOff)
    XCTAssertFalse(first)
    let resource = VitalHealthKitStore.remapResource(.body)
    let saved = try XCTUnwrap(storage.historicalBackfill(for: resource))
    try storage.setLocalSyncState(state(expiresAt: .distantPast))
    await client.sync(resource, [])
    XCTAssertEqual(SyncProgressStore.shared.get().backfillTypes[resource.wrapped.backfillType]?.latestSync?.start, saved.logStart)
    try storage.setLocalSyncState(original)
    failUpload = false
    let completed = try await client.history.syncHistoricalWindows([], handOff: client.dailyHandOff)
    XCTAssertTrue(completed)
    let logs = SyncProgressStore.shared.get().backfillTypes[resource.wrapped.backfillType]?.syncs.filter { $0.start == saved.logStart }
    XCTAssertEqual(logs?.count, 1)
    XCTAssertEqual(logs?.first?.lastStatus, .completed)
  }

  func testFailingResourceDoesNotBlockOtherHistoryAndRetriesNextSync() async throws {
    let storage = VitalHealthKitStorage(storage: .debug)
    try storage.setLocalSyncState(state())
    var store = VitalHealthKitStore.debug
    store.authorizationState = { _ in ([.body: true, .vitals(.heartRate): true], [:], []) }
    var failBody = true
    var bodyAttempts = 0
    store.readResource = { resource, _, _, _ in
      if resource.wrapped == .body {
        bodyAttempts += 1
        if failBody { throw URLError(.networkConnectionLost) }
        return (nil, [])
      }
      return (.timeSeries(.heartRate([])), [])
    }
    var backend = VitalClientProtocol.debug
    backend.sdkStartHistoricalStage = { _ in }
    let client = VitalHealthKitClient(configuration: .init(value: .init()), store: store, storage: storage, vitalClient: backend)
    let first = try await client.history.syncHistoricalWindows([], handOff: client.dailyHandOff)
    XCTAssertFalse(first)
    XCTAssertEqual(bodyAttempts, 1)
    XCTAssertFalse(storage.historicalStageDone(for: VitalHealthKitStore.remapResource(.body)))
    XCTAssertTrue(storage.historicalStageDone(for: VitalHealthKitStore.remapResource(.vitals(.heartRate))))
    failBody = false
    let retried = try await client.history.syncHistoricalWindows([], handOff: client.dailyHandOff)
    XCTAssertTrue(retried)
    XCTAssertTrue(storage.historicalStageDone(for: VitalHealthKitStore.remapResource(.body)))
  }

  func testSleepContextUsesConsentBoundsBeyondConfiguredDepthInHistoryAndDaily() async throws {
    let storage = VitalHealthKitStorage(storage: .debug)
    let permittedStart = Date.dateAgo(state().historicalStageAnchor, days: 120)
    let permittedEnd = state().historicalStageAnchor.addingTimeInterval(3600)
    try storage.setLocalSyncState(state(days: 7, ingestionStart: permittedStart, ingestionEnd: permittedEnd))
    var store = VitalHealthKitStore.debug
    store.authorizationState = { _ in ([.sleep: true], [:], []) }
    var contexts: [(Stage, Range<Date>?)] = []
    store.readResource = { _, instruction, _, options in
      contexts.append((instruction.stage, options.sleepContextBounds))
      return (.summary(.sleep(SleepPatch(sleep: []))), [])
    }
    var backend = VitalClientProtocol.debug
    backend.sdkStartHistoricalStage = { _ in }
    let client = VitalHealthKitClient(configuration: .init(value: .init()), store: store, storage: storage, vitalClient: backend)
    let completed = try await client.history.syncHistoricalWindows([], handOff: client.dailyHandOff)
    XCTAssertTrue(completed)
    XCTAssertTrue(contexts.contains { $0.0 == .historical })
    XCTAssertTrue(contexts.contains { $0.0 == .daily })
    XCTAssertTrue(contexts.allSatisfy { $0.1 == permittedStart ..< permittedEnd })
  }

  func testEmptyRevalidatedHistoryClearsPendingStateAndStartsDailySync() async throws {
    for hasSavedWindow in [false, true] {
      let startedAt = Date()
      let storage = VitalHealthKitStorage(storage: .debug)
      let resource = VitalHealthKitStore.remapResource(.body)
      if hasSavedWindow {
        let saved = try XCTUnwrap(HistoricalBackfill.make(state: state(), resource: .body, permissions: []))
        try storage.setHistoricalBackfill(saved, for: resource)
        let cursor = StoredAnchor(key: "page", anchor: nil, date: saved.windowStart, vitalAnchors: nil)
        storage.historicalStorage(for: resource, backfill: saved).store(entity: cursor)
      }

      let start = state().historicalEndDate.addingTimeInterval(1)
      let end = start.addingTimeInterval(3600)
      try storage.setLocalSyncState(state(ingestionStart: start, ingestionEnd: end))

      var store = VitalHealthKitStore.debug
      store.authorizationState = { _ in ([.body: true], [:], []) }
      var reads: [Stage] = []
      store.readResource = { _, instruction, _, _ in
        reads.append(instruction.stage)
        return (nil, [])
      }
      var backend = VitalClientProtocol.debug
      var registrations = 0
      var uploads = 0
      backend.sdkStartHistoricalStage = { _ in registrations += 1 }
      backend.post = { _, _, _, _, _, _ in uploads += 1 }
      let client = VitalHealthKitClient(
        configuration: .init(value: .init()),
        store: store,
        storage: storage,
        vitalClient: backend
      )
      let completed = try await client.history.syncHistoricalWindows([], handOff: client.dailyHandOff)
      XCTAssertTrue(completed)
      XCTAssertEqual(reads, [.daily])
      XCTAssertEqual(registrations, 0)
      XCTAssertEqual(uploads, 0)
      XCTAssertNil(try storage.historicalBackfill(for: resource))
      XCTAssertFalse(storage.dump().keys.contains { $0.hasPrefix("history/") })
      XCTAssertTrue(storage.historicalStageDone(for: resource))

      let logs = SyncProgressStore.shared.get().backfillTypes[resource.wrapped.backfillType]?.syncs ?? []
      let newStatuses = logs.filter { $0.start >= startedAt }.flatMap(\.statuses)
      XCTAssertFalse(newStatuses.contains { $0.type == .error })
    }
  }

  func testIngestionStartMovedPastAnchorMidBackfillUploadsDailyFromNewStart() async throws {
    let storage = VitalHealthKitStorage(storage: .debug)
    let resource = VitalHealthKitStore.remapResource(.vitals(.heartRate))
    let original = state(expiresAt: .distantPast)
    try storage.setLocalSyncState(original)
    var pending = try XCTUnwrap(HistoricalBackfill.make(state: original, resource: resource.wrapped, permissions: []))
    pending.advance()
    XCTAssertFalse(pending.completed)
    try storage.setHistoricalBackfill(pending, for: resource)

    let start = original.historicalStageAnchor.addingTimeInterval(3600)
    let end = start.addingTimeInterval(3600)
    let sample = LocalQuantitySample(value: 60, date: start, unit: .bpm)
    let payload = ProcessedResourceData.timeSeries(.heartRate([sample]))
    var dailyQueries: [Range<Date>] = []
    var store = VitalHealthKitStore.debug
    store.authorizationState = { _ in ([.vitals(.heartRate): true], [:], []) }
    store.readResource = { _, instruction, _, _ in
      guard instruction.stage == .daily else {
        XCTFail("Expected a daily read after revalidation")
        return (nil, [])
      }

      dailyQueries.append(instruction.query)
      return (payload, [])
    }

    var uploads: [ProcessedResourceData] = []
    var backend = VitalClientProtocol.debug
    backend.sdkStateSync = { _ in
      let response: [String: Any] = [
        "status": "active",
        "ingestionStart": start.timeIntervalSinceReferenceDate,
        "requestEndDate": end.timeIntervalSinceReferenceDate,
      ]
      let body = try JSONSerialization.data(withJSONObject: response)
      return try JSONDecoder().decode(UserSDKSyncStateResponse.self, from: body)
    }
    backend.sdkStartHistoricalStage = { _ in XCTFail("Expected no historical stage registration") }
    backend.post = { data, stage, _, _, _, _ in
      guard case .daily = stage else {
        XCTFail("Expected a daily upload after revalidation")
        return
      }

      uploads.append(data)
    }

    let client = VitalHealthKitClient(
      configuration: .init(value: .init()),
      store: store,
      storage: storage,
      vitalClient: backend
    )
    let completed = try await client.history.syncHistoricalWindows([], handOff: client.dailyHandOff)
    XCTAssertTrue(completed)
    XCTAssertEqual(dailyQueries, [start ..< end])
    XCTAssertEqual(uploads, [payload])
    XCTAssertNil(try storage.historicalBackfill(for: resource))
    XCTAssertTrue(storage.historicalStageDone(for: resource))
  }

  func testWorkoutDailyFollowupWaitsForStreamHistoryToComplete() async throws {
    for emptyDomain in [false, true] {
      let storage = VitalHealthKitStorage(storage: .debug)
      let end = state().historicalEndDate.addingTimeInterval(3600)
      let start = emptyDomain ? state().historicalEndDate.addingTimeInterval(1) : .distantPast
      try storage.setLocalSyncState(state(days: 7, ingestionStart: start, ingestionEnd: end))
      let workout = VitalHealthKitStore.remapResource(.workout)
      let workoutStream = VitalHealthKitStore.remapResource(.workoutStream)
      if emptyDomain {
        storage.markHistoricalStageDone(for: workout)
      }

      var store = VitalHealthKitStore.debug
      store.authorizationState = { _ in ([.workout: true, .workoutStream: true], [:], []) }
      var dailyWorkouts = 0
      var streamAttempts: [Stage] = []
      store.readResource = { resource, instruction, _, _ in
        if resource.wrapped == .workoutStream {
          streamAttempts.append(instruction.stage)
          if instruction.stage == .historical {
            throw URLError(.networkConnectionLost)
          }

          return (nil, [])
        }

        if instruction.stage == .daily {
          dailyWorkouts += 1
        }

        return (.summary(.workout(WorkoutPatch(workouts: []))), [])
      }
      var backend = VitalClientProtocol.debug
      backend.sdkStartHistoricalStage = { _ in }
      let client = VitalHealthKitClient(
        configuration: .init(value: .init()),
        store: store,
        storage: storage,
        vitalClient: backend
      )
      let completed = try await client.history.syncHistoricalWindows([], handOff: client.dailyHandOff)
      XCTAssertTrue(storage.historicalStageDone(for: workout))
      let streamDone = storage.historicalStageDone(for: workoutStream)
      if emptyDomain {
        XCTAssertTrue(completed)
        XCTAssertTrue(streamDone)
        XCTAssertFalse(streamAttempts.isEmpty)
        XCTAssertTrue(streamAttempts.allSatisfy { $0 == .daily })
        XCTAssertEqual(dailyWorkouts, 1)
      } else {
        XCTAssertFalse(completed)
        XCTAssertFalse(streamDone)
        XCTAssertEqual(streamAttempts, [.historical])
        XCTAssertEqual(dailyWorkouts, 0)
      }
    }
  }
  @MainActor
  func testForegroundHistoryOutlivesItsTriggerAndCoalescesRepeatedTriggers() async throws {
    let previous = AppStateTracker.shared.state.status
    AppStateTracker.shared.transition(to: .foreground)
    defer { AppStateTracker.shared.transition(to: previous) }
    let storage = concurrentStorage()
    try storage.setLocalSyncState(state())
    let resource = VitalHealthKitStore.remapResource(.body)
    let blocked = ProtectedBox<CancellationAwareContinuation<Void>>()
    var reads = 0
    var store = VitalHealthKitStore.debug
    store.authorizationState = { _ in ([.body: true], [:], []) }
    store.readResource = { _, _, _, _ in
      let firstRead = await MainActor.run { reads += 1; return reads == 1 }
      if firstRead {
        try await withCancellationAwareContinuation { blocked.set(value: $0) }
      }
      return (nil, [])
    }
    var backend = VitalClientProtocol.debug
    var recent = 0
    backend.post = { _, _, _, _, _, chunk in
      if chunk?.isLastBatch == true { await MainActor.run { recent += 1 } }
    }
    backend.sdkStartHistoricalStage = { _ in }
    let client = VitalHealthKitClient(configuration: .init(value: .init()), store: store, storage: storage, vitalClient: backend)
    await client.sync(resource, [.healthKit])
    await waitUntil { !blocked.isNil() }
    XCTAssertFalse(storage.historicalStageDone(for: resource))
    await client.sync(resource, [.healthKit])
    XCTAssertEqual(reads, 1)
    let continuation = try XCTUnwrap(blocked.clean())
    continuation.resume(returning: ())
    await waitUntil { storage.historicalStageDone(for: resource) }
    XCTAssertEqual(recent, 1)
    try await Task.sleep(nanoseconds: 50_000_000)
    let afterCompletion = reads
    client.history.appStateDidChange(handOff: client.dailyHandOff)
    try await Task.sleep(nanoseconds: 50_000_000)
    XCTAssertEqual(reads, afterCompletion)
  }

  @MainActor
  func testForegroundHistoryPausesAfterBackgroundBudgetAndResumesWithoutNewData() async throws {
    let previous = AppStateTracker.shared.state.status
    AppStateTracker.shared.transition(to: .foreground)
    defer { AppStateTracker.shared.transition(to: previous) }
    let storage = concurrentStorage()
    let local = state()
    try storage.setLocalSyncState(local)
    let resource = VitalHealthKitStore.remapResource(.body)
    let blocked = ProtectedBox(value: false)
    let cancelled = ProtectedBox(value: false)
    var delayOlderWindow = true
    var store = VitalHealthKitStore.debug
    store.authorizationState = { _ in ([.body: true], [:], []) }
    store.readResource = { _, instruction, _, _ in
      if instruction.stage == .historical && instruction.query.upperBound < local.historicalEndDate && delayOlderWindow {
        delayOlderWindow = false
        blocked.set(value: true)
        do { try await Task.sleep(nanoseconds: 60 * NSEC_PER_SEC) }
        catch { cancelled.set(value: true); throw error }
      }
      return (nil, [])
    }
    var backend = VitalClientProtocol.debug
    var recent = 0
    var final = 0
    backend.post = { _, _, _, _, isFinal, chunk in
      if isFinal { final += 1 }
      if chunk?.isLastBatch == true { recent += 1 }
    }
    backend.sdkStartHistoricalStage = { _ in }
    let client = VitalHealthKitClient(configuration: .init(value: .init()), store: store, storage: storage, vitalClient: backend)
    await client.sync(resource, [.healthKit])
    await waitUntil { blocked.value == true }
    let checkpoint = try XCTUnwrap(storage.historicalBackfill(for: resource))
    AppStateTracker.shared.transition(to: .background)
    client.history.appStateDidChange(handOff: client.dailyHandOff)
    await waitUntil(timeout: 25) { cancelled.value == true }
    XCTAssertFalse(storage.historicalStageDone(for: resource))
    XCTAssertEqual(try storage.historicalBackfill(for: resource)?.windowEnd, checkpoint.windowEnd)
    XCTAssertEqual(recent, 1)
    AppStateTracker.shared.transition(to: .foreground)
    client.history.appStateDidChange(handOff: client.dailyHandOff)
    await waitUntil { storage.historicalStageDone(for: resource) }
    XCTAssertEqual(recent, 1)
    XCTAssertEqual(final, 1)
    XCTAssertEqual(try storage.historicalBackfill(for: resource)?.logStart, checkpoint.logStart)
  }

  @MainActor
  func testLegacyHistoryKeepsItsExistingForegroundExecution() async throws {
    let previous = AppStateTracker.shared.state.status
    AppStateTracker.shared.transition(to: .foreground)
    defer { AppStateTracker.shared.transition(to: previous) }
    let storage = concurrentStorage()
    let local = state(modern: false)
    try storage.setLocalSyncState(local)
    let resource = VitalHealthKitStore.remapResource(.body)
    var reads = 0
    var store = VitalHealthKitStore.debug
    store.authorizationState = { _ in ([.body: true], [:], []) }
    store.readResource = { _, instruction, _, _ in
      reads += 1
      XCTAssertEqual(instruction.stage, reads == 1 ? .historical : .daily)
      XCTAssertEqual(instruction.query.lowerBound, local.historicalStartDate(for: .body))
      return (.summary(.body(BodyPatch(timeZones: [:]))), [])
    }
    var backend = VitalClientProtocol.debug
    backend.sdkStartHistoricalStage = { XCTAssertFalse($0.supportsHistoricalProgress) }
    backend.post = { _, _, _, _, final, chunk in XCTAssertTrue(final); XCTAssertNil(chunk) }
    let client = VitalHealthKitClient(configuration: .init(value: .init()), store: store, storage: storage, vitalClient: backend)
    client.history.appStateDidChange(handOff: client.dailyHandOff)
    await client.sync(resource, [.healthKit])
    XCTAssertTrue(storage.historicalStageDone(for: resource))
    XCTAssertEqual(reads, 1)
    await client.sync(resource, [.healthKit])
    XCTAssertEqual(reads, 2)
  }
  @MainActor
  func testResetClosesPendingForegroundWorkBeforeAcceptingAnotherRun() async throws {
    let previous = AppStateTracker.shared.state.status
    AppStateTracker.shared.transition(to: .foreground)
    defer { AppStateTracker.shared.transition(to: previous) }
    let storage = concurrentStorage()
    try storage.setLocalSyncState(state())
    let resource = VitalHealthKitStore.remapResource(.body)
    let disabling = ProtectedBox(value: false)
    let unblockReset = ProtectedBox<CancellationAwareContinuation<Void>>()
    var reads = 0
    var store = VitalHealthKitStore.debug
    store.authorizationState = { _ in ([.body: true], [:], []) }
    store.readResource = { _, _, _, _ in reads += 1; return (nil, []) }
    store.disableBackgroundDelivery = {
      disabling.set(value: true)
      try? await withCancellationAwareContinuation { unblockReset.set(value: $0) }
    }
    var backend = VitalClientProtocol.debug
    backend.sdkStartHistoricalStage = { _ in }
    let client = VitalHealthKitClient(configuration: .init(value: .init()), store: store, storage: storage, vitalClient: backend)
    XCTAssertTrue(client.history.resumeForegroundHistoricalSync(
      [.healthKit],
      handOff: client.dailyHandOff
    ))
    AppStateTracker.shared.transition(to: .terminating)
    client.history.appStateDidChange(handOff: client.dailyHandOff)
    let reset = Task { await client.resetAutoSync() }
    await waitUntil { disabling.value == true && unblockReset.value != nil }
    AppStateTracker.shared.transition(to: .foreground)
    let before = reads
    client.history.appStateDidChange(handOff: client.dailyHandOff)
    try await Task.sleep(nanoseconds: 50_000_000)
    XCTAssertEqual(reads, before)
    unblockReset.value?.resume(returning: ())
    await reset.value
    XCTAssertNil(storage.getLocalSyncState())
    try storage.setLocalSyncState(state())
    client.history.appStateDidChange(handOff: client.dailyHandOff)
    await waitUntil { storage.historicalStageDone(for: resource) }
  }
}
