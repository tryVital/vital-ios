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
  /// Returns as soon as `condition` holds. The timeout only bounds a failing test, so it is
  /// generous: CI runners can be much slower than a local machine.
  func waitUntil(timeout: TimeInterval = 30, _ condition: @escaping () -> Bool) async {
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
    teamDataPullPreferences: TeamDataPullPreferences? = nil,
    historicalStageAnchor: Date? = nil
  ) -> LocalSyncState {
    let end = historicalStageAnchor ?? ISO8601DateFormatter().date(from: "2026-11-27T12:00:00Z")!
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
    XCTAssertEqual(window.prioritizedWindow(done: true)?.startDate, "2026-10-29")
    XCTAssertEqual(window.prioritizedWindow(done: true)?.endDate, "2026-11-27")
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

  func testHistoricalStageRegistrationDecodesNewAndLegacyResponses() async throws {
    let decoder = makeClient(environment: .sandbox(.us)).configuration.decoder
    let id = UUID()
    let bodies: [(String, UUID?)] = [
      ("{\"historical_pull_id\":\"\(id.uuidString)\"}", id),
      ("{\"historical_pull_id\":null}", nil),
      ("{}", nil),
      ("null", nil),
      ("", nil),
    ]

    for (body, expectedID) in bodies {
      let response: UserSDKHistoricalStageBeginResponse? = try await decode(Data(body.utf8), using: decoder)
      XCTAssertEqual(response?.historicalPullID, expectedID)
    }
  }

  func testHistoricalPayloadUsesBackendJSONKeys() throws {
    let zone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
    let backfill = try XCTUnwrap(
      HistoricalBackfill.make(state: state(), resource: .body, permissions: [], timeZone: zone)
    )
    let prioritizedWindow = try XCTUnwrap(backfill.prioritizedWindow(done: true))
    let pullID = UUID()
    let payload = TaggedPayload(
      stage: .historical(start: backfill.historyStart, end: backfill.historyEnd),
      timeZone: zone,
      provider: .appleHealthKit,
      data: VitalAnyEncodable([Int]()),
      isFinalChunk: false,
      prioritizedWindow: prioritizedWindow,
      historicalPullID: pullID,
      skippedWindows: nil
    )

    let encoder = makeClient(environment: .sandbox(.us)).configuration.encoder
    let encoded = try encoder.encode(payload)
    let json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    let marker = try XCTUnwrap(json["prioritized_window"] as? [String: Any])
    XCTAssertEqual(Set(marker.keys), ["start_date", "end_date", "done"])
    XCTAssertEqual(marker["start_date"] as? String, "2026-10-29")
    XCTAssertEqual(marker["end_date"] as? String, "2026-11-27")
    XCTAssertEqual(marker["done"] as? Bool, true)
    XCTAssertEqual(json["is_final_chunk"] as? Bool, false)
    XCTAssertEqual(json["historical_pull_id"] as? String, pullID.uuidString)
    XCTAssertNil(json["historical_pull_i_d"])
    XCTAssertNil(json["historical_chunk"])

    let legacyPayload = TaggedPayload(
      stage: .historical(start: backfill.historyStart, end: backfill.historyEnd),
      timeZone: zone,
      data: VitalAnyEncodable([Int]())
    )
    let legacyData = try encoder.encode(legacyPayload)
    let legacyJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: legacyData) as? [String: Any])
    XCTAssertFalse(legacyJSON.keys.contains("historical_pull_id"))
  }

  func testShortHistoriesCompleteWithoutProgressAndLegacyKeepsMode() throws {
    for days in [7, 30] {
      let window = try XCTUnwrap(HistoricalBackfill.make(state: state(days: days), resource: .body, permissions: []))
      XCTAssertNil(window.prioritizedWindow(done: true))
    }
    XCTAssertNil(HistoricalBackfill.make(state: state(modern: false), resource: .body, permissions: []))
    let encoder = JSONEncoder()
    let old = try JSONSerialization.jsonObject(with: encoder.encode(state())) as! [String: Any]
    var legacy = old
    legacy.removeValue(forKey: "sampleQueryHistory")
    XCTAssertFalse(try JSONDecoder().decode(LocalSyncState.self, from: JSONSerialization.data(withJSONObject: legacy)).sampleQueryHistory)
  }

  func testHistoricalBookmarkWithoutFailureCountStartsAtZero() throws {
    let window = try XCTUnwrap(HistoricalBackfill.make(state: state(), resource: .body, permissions: []))
    let encoded = try JSONEncoder().encode(window)
    var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    legacy.removeValue(forKey: "failedAttempts")
    let data = try JSONSerialization.data(withJSONObject: legacy)
    let decoded = try JSONDecoder().decode(HistoricalBackfill.self, from: data)
    XCTAssertEqual(decoded.generation, window.generation)
    XCTAssertEqual(decoded.failedAttempts, 0)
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
    backend.sdkStartHistoricalStage = { _ in nil }
    let client = VitalHealthKitClient(
      configuration: .init(value: .init()),
      store: store,
      storage: storage,
      vitalClient: backend
    )

    let completed = try await client.history.syncHistoricalWindows([])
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
    let pullIDs: [BackfillType: UUID] = [
      VitalResource.body.backfillType: UUID(),
      VitalResource.vitals(.heartRate).backfillType: UUID(),
    ]
    var uploads: [(Bool, SDKPrioritizedWindow?)] = []
    backend.post = { data, _, _, _, final, prioritizedWindow, pullID, _ in
      let resource: VitalResource
      if case .summary(.body(_)) = data {
        resource = .body
      } else {
        resource = .vitals(.heartRate)
      }

      XCTAssertEqual(pullID, pullIDs[resource.backfillType])
      uploads.append((final, prioritizedWindow))
    }
    var registrations: [UserSDKHistoricalStageBeginBody] = []
    backend.sdkStartHistoricalStage = { body in
      XCTAssertFalse(windows.contains { $0.0.backfillType == body.backfillType })
      registrations.append(body)
      return pullIDs[body.backfillType]
    }
    let client = VitalHealthKitClient(configuration: .init(value: .init()), store: store, storage: storage, vitalClient: backend)
    let completed = try await client.history.syncHistoricalWindows([])
    XCTAssertTrue(completed)
    XCTAssertEqual(windows.prefix(2).map { $0.1.upperBound }, [local.historicalEndDate, local.historicalEndDate])
    XCTAssertEqual(Set(windows.prefix(2).map { $0.0 }).count, 2)
    XCTAssertEqual(uploads.filter { $0.1?.done == true }.count, 2)
    XCTAssertEqual(uploads.filter { $0.0 }.count, 2)
    for resource in [VitalResource.body, .vitals(.heartRate)] {
      let saved = try XCTUnwrap(storage.historicalBackfill(for: VitalHealthKitStore.remapResource(resource)))
      XCTAssertEqual(storage.historicalPull(for: resource.backfillType)?.pullID, pullIDs[resource.backfillType])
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
    backend.sdkStartHistoricalStage = { body in
      registrations.append(body)
      return UUID()
    }
    let client = VitalHealthKitClient(
      configuration: .init(value: .init()),
      store: store,
      storage: storage,
      vitalClient: backend
    )
    let completed = try await client.history.syncHistoricalWindows([])
    XCTAssertTrue(completed)
    XCTAssertEqual(registrations.count, 1)
    let registration = try XCTUnwrap(registrations.first)
    XCTAssertEqual(registration.backfillType, VitalResource.workout.backfillType)
    XCTAssertEqual(registration.rangeStart, expectedStart)
    XCTAssertEqual(registration.rangeEnd, local.historicalEndDate)
  }

  func testSyncStateResponseDecodesPullPreferencesWithoutTeamDefault() async throws {
    let decoder = makeClient(environment: .sandbox(.us)).configuration.decoder
    let preferencesBodies = [
      """
      {"historical_days_to_pull": null, "backfill_type_overrides": {"workouts": {"historical_days_to_pull": 7}}}
      """,
      """
      {"backfill_type_overrides": {"workouts": {"historical_days_to_pull": 7}}}
      """,
    ]

    for preferencesBody in preferencesBodies {
      let body = """
      {"status": "active", "ingestion_start": null, "request_start_date": null, "request_end_date": null, "pull_preferences": \(preferencesBody)}
      """
      let response: UserSDKSyncStateResponse = try await decode(Data(body.utf8), using: decoder)
      let preferences = try XCTUnwrap(response.pullPreferences)
      XCTAssertNil(preferences.historicalDaysToPull)
      XCTAssertEqual(preferences.backfillTypeOverrides?[VitalResource.workout.backfillType]?.historicalDaysToPull, 7)
    }
  }

  func testHistoricalStartDateWithoutTeamDefaultUsesOverrideOrDefaultDaysToBackfill() throws {
    let json = """
    {
      "historicalDaysToPull": null,
      "backfillTypeOverrides": {
        "workouts": { "historicalDaysToPull": 7 }
      }
    }
    """
    let preferences = try JSONDecoder().decode(TeamDataPullPreferences.self, from: Data(json.utf8))
    let local = state(days: 30, teamDataPullPreferences: preferences)

    XCTAssertEqual(local.historicalStartDate(for: .workout), Date.dateAgo(local.historicalStageAnchor, days: 7))
    XCTAssertEqual(local.historicalStartDate(for: .vitals(.heartRate)), Date.dateAgo(local.historicalStageAnchor, days: 30))
    XCTAssertEqual(local.historicalStartDate(for: .body), Date.dateAgo(local.historicalStageAnchor, days: 30))
  }

  func testPersistedPullPreferencesDecodeWithAndWithoutTeamDefault() throws {
    // Persisted by SDK versions that required a team default.
    let legacyJSON = """
    {
      "historicalDaysToPull": 90,
      "backfillTypeOverrides": {
        "workouts": { "historicalDaysToPull": 7 }
      }
    }
    """
    let legacy = try JSONDecoder().decode(TeamDataPullPreferences.self, from: Data(legacyJSON.utf8))
    let storage = VitalHealthKitStorage(storage: .debug)
    try storage.setLocalSyncState(state(teamDataPullPreferences: legacy))
    let restoredLegacy = try XCTUnwrap(storage.getLocalSyncState()?.teamDataPullPreferences)
    XCTAssertEqual(restoredLegacy.historicalDaysToPull, 90)
    XCTAssertEqual(restoredLegacy.backfillTypeOverrides?[VitalResource.workout.backfillType]?.historicalDaysToPull, 7)

    let noDefaultJSON = """
    {
      "backfillTypeOverrides": {
        "workouts": { "historicalDaysToPull": 7 }
      }
    }
    """
    let noDefault = try JSONDecoder().decode(TeamDataPullPreferences.self, from: Data(noDefaultJSON.utf8))
    try storage.setLocalSyncState(state(teamDataPullPreferences: noDefault))
    let restoredNoDefault = try XCTUnwrap(storage.getLocalSyncState()?.teamDataPullPreferences)
    XCTAssertNil(restoredNoDefault.historicalDaysToPull)
    XCTAssertEqual(restoredNoDefault.backfillTypeOverrides?[VitalResource.workout.backfillType]?.historicalDaysToPull, 7)
  }

  func testUploadFailureDoesNotAdvanceCursorOrCompleteHistory() async throws {
    let storage = VitalHealthKitStorage(storage: .debug)
    try storage.setLocalSyncState(state())
    var store = VitalHealthKitStore.debug
    store.authorizationState = { _ in ([.body: true], [:], []) }
    store.readResource = { _, _, _, _ in (nil, []) }
    var backend = VitalClientProtocol.debug
    var fail = true
    var registrations = 0
    let registeredID = UUID()
    backend.post = { _, _, _, _, _, _, pullID, _ in
      XCTAssertEqual(pullID, registeredID)
      if fail {
        throw URLError(.networkConnectionLost)
      }
    }
    backend.sdkStartHistoricalStage = { body in
      registrations += 1
      return registeredID
    }
    let client = VitalHealthKitClient(configuration: .init(value: .init()), store: store, storage: storage, vitalClient: backend)
    let failed = try await client.history.syncHistoricalWindows([])
    XCTAssertFalse(failed)
    let resource = VitalHealthKitStore.remapResource(.body)
    let saved = try XCTUnwrap(storage.historicalBackfill(for: resource))
    XCTAssertEqual(saved.windowEnd, saved.historyEnd)
    XCTAssertEqual(storage.historicalPull(for: .body)?.pullID, registeredID)
    XCTAssertFalse(storage.historicalStageDone(for: resource))
    fail = false
    let retried = try await client.history.syncHistoricalWindows([])
    XCTAssertTrue(retried)
    XCTAssertEqual(registrations, 1)
    XCTAssertTrue(storage.historicalStageDone(for: resource))
  }
  func testLegacyPrioritizationDoesNotWaitForUnsyncedWorkoutStream() async throws {
    let storage = VitalHealthKitStorage(storage: .debug)
    try storage.setLocalSyncState(state(modern: false))
    SyncProgressStore.shared.clear()
    var store = VitalHealthKitStore.debug
    store.authorizationState = { _ in ([.workout: true, .workoutStream: true, .vitals(.glucose): true], [:], []) }
    let client = VitalHealthKitClient(configuration: .init(value: .init()), store: store, storage: storage, vitalClient: .debug)
    let glucose = VitalHealthKitStore.remapResource(.vitals(.glucose))

    // An unsynced workout history still holds glucose back.
    let waitsForWorkout = try await client.prioritizeSync(glucose, [])
    XCTAssertFalse(waitsForWorkout)

    // A workout stream that never synced does not.
    storage.markHistoricalStageDone(for: VitalHealthKitStore.remapResource(.workout))
    let admitted = try await client.prioritizeSync(glucose, [])
    XCTAssertTrue(admitted)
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
    let pullID = UUID()
    var uploads: [(Bool, Bool)] = []
    backend.post = { _, _, _, _, final, prioritizedWindow, uploadPullID, _ in
      // Workouts and their streams both upload to the workouts endpoint and share one pull.
      XCTAssertEqual(uploadPullID, pullID)
      uploads.append((final, prioritizedWindow?.done == true))
    }
    var registrations: [UserSDKHistoricalStageBeginBody] = []
    backend.sdkStartHistoricalStage = { body in
      registrations.append(body)
      return pullID
    }
    let client = VitalHealthKitClient(configuration: .init(value: .init()), store: store, storage: storage, vitalClient: backend)
    let failed = try await client.history.syncHistoricalWindows([])
    XCTAssertFalse(failed)
    XCTAssertEqual(uploads.count, 1)
    XCTAssertFalse(uploads[0].0)
    XCTAssertFalse(uploads[0].1)
    failStream = false
    let retried = try await client.history.syncHistoricalWindows([])
    XCTAssertTrue(retried)
    XCTAssertEqual(uploads.filter { $0.0 }.count, 1)
    XCTAssertEqual(uploads.filter { $0.1 }.count, 1)
    // One shared pull: the second resource reuses the first one's registration.
    XCTAssertEqual(registrations.count, 1)
    XCTAssertEqual(registrations.first?.backfillType, VitalResource.workout.backfillType)
  }

  func testUntrackedPullSendsNoProgressMarkerAndRegistersAgain() async throws {
    let storage = VitalHealthKitStorage(storage: .debug)
    try storage.setLocalSyncState(state())
    var store = VitalHealthKitStore.debug
    store.authorizationState = { _ in ([.body: true], [:], []) }
    store.readResource = { _, _, _, _ in (nil, []) }

    var trackedID: UUID? = nil
    var registrations = 0
    var keys: [UUID] = []
    var markers: [SDKPrioritizedWindow?] = []
    var uploadIDs: [UUID?] = []
    var failUpload = true
    var backend = VitalClientProtocol.debug
    backend.sdkStartHistoricalStage = { body in
      registrations += 1
      // The windowed path always registers a tracked pull.
      XCTAssertNotNil(body.idempotencyKey)
      if let key = body.idempotencyKey {
        keys.append(key)
      }
      return trackedID
    }
    backend.post = { _, _, _, _, _, prioritizedWindow, pullID, _ in
      markers.append(prioritizedWindow)
      uploadIDs.append(pullID)
      if failUpload {
        throw URLError(.networkConnectionLost)
      }
    }
    let client = VitalHealthKitClient(
      configuration: .init(value: .init()),
      store: store,
      storage: storage,
      vitalClient: backend
    )

    // e.g. the connection was paused: the backend does not track the pull.
    let untracked = try await client.history.syncHistoricalWindows([])
    XCTAssertFalse(untracked)
    XCTAssertEqual(registrations, 1)
    XCTAssertEqual(markers.count, 1)
    XCTAssertNil(markers[0])
    XCTAssertNil(uploadIDs[0])

    let resumedID = UUID()
    trackedID = resumedID
    failUpload = false
    markers.removeAll()
    uploadIDs.removeAll()
    let tracked = try await client.history.syncHistoricalWindows([])
    XCTAssertTrue(tracked)
    XCTAssertEqual(registrations, 2)
    // A retry is the same pull, so it sends the same key.
    XCTAssertEqual(Set(keys).count, 1)
    XCTAssertNotNil(markers.first ?? nil)
    XCTAssertTrue(uploadIDs.allSatisfy { $0 == resumedID })
    let resource = VitalHealthKitStore.remapResource(.body)
    XCTAssertTrue(storage.historicalStageDone(for: resource))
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
    backend.post = { _, _, _, _, _, _, _, _ in
      attempts += 1
      try await Task.sleep(nanoseconds: 10_000_000)
      throw URLError(.networkConnectionLost)
    }
    backend.sdkStartHistoricalStage = { body in
      return nil
    }
    let client = VitalHealthKitClient(configuration: .init(value: .init()), store: store, storage: storage, vitalClient: backend)
    let result = try await client.history.syncHistoricalWindows([])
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

  @MainActor
  func testBackgroundDeliveryFinishesAllDailyUploadsBeforeOneHistoryPass() async throws {
    let result = try await runBackgroundDeliveryBatch(blockHistoryUntilDeadline: false)
    XCTAssertTrue(result.completed)
    XCTAssertEqual(result.uploads.map { $0.stage }, [.daily, .daily, .daily, .historical, .historical, .historical])
    XCTAssertEqual(result.uploads.prefix(3).map { $0.name }, result.expectedNames)
    // A second nudge would retry all three transient historical failures.
    XCTAssertEqual(Set(result.uploads.dropFirst(3).map { $0.name }), Set(result.expectedNames))
  }

  @MainActor
  func testBackgroundDeliveryDeadlineCancelsHistoryAfterAllDailyUploads() async throws {
    let result = try await runBackgroundDeliveryBatch(blockHistoryUntilDeadline: true)
    XCTAssertFalse(result.completed)
    XCTAssertTrue(result.historyCancelled)
    XCTAssertEqual(result.uploads.map { $0.stage }, [.daily, .daily, .daily, .historical])
    XCTAssertEqual(result.uploads.prefix(3).map { $0.name }, result.expectedNames)
  }

  @MainActor
  private func runBackgroundDeliveryBatch(
    blockHistoryUntilDeadline: Bool
  ) async throws -> (
    completed: Bool,
    uploads: [(stage: Stage, name: String)],
    expectedNames: [String],
    historyCancelled: Bool
  ) {
    let previous = AppStateTracker.shared.state.status
    AppStateTracker.shared.transition(to: .background)
    defer { AppStateTracker.shared.transition(to: previous) }

    let start = Date().addingTimeInterval(-3600)
    let local = state(days: 7, historicalStageAnchor: start)
    let storage = VitalHealthKitStorage(storage: .debug)
    try storage.setLocalSyncState(local)
    let sample = LocalQuantitySample(value: 60, date: start, unit: .bpm)
    let payloads: [VitalResource: ProcessedResourceData] = [
      .vitals(.bloodOxygen): .timeSeries(.bloodOxygen([sample])),
      .vitals(.respiratoryRate): .timeSeries(.respiratoryRate([sample])),
      .vitals(.heartRate): .timeSeries(.heartRate([sample])),
    ]
    let resources = payloads.keys.map(VitalHealthKitStore.remapResource)
      .sorted { $0.wrapped.priority < $1.wrapped.priority }
    let expectedNames = try resources.map { resource in
      try XCTUnwrap(payloads[resource.wrapped]).name
    }

    var store = VitalHealthKitStore.debug
    store.authorizationState = { _ in (payloads.mapValues { _ in true }, [:], []) }
    store.readResource = { resource, _, _, _ in (payloads[resource.wrapped], []) }
    var uploads: [(stage: Stage, name: String)] = []
    var historyCancelled = false
    var signalHistoryStarted: AsyncStream<Void>.Continuation!
    let historyStarted = AsyncStream<Void> { signalHistoryStarted = $0 }
    var backend = VitalClientProtocol.debug
    backend.sdkStartHistoricalStage = { _ in nil }
    backend.post = { data, stage, _, _, _, _, _, _ in
      switch stage {
      case .daily:
        await MainActor.run { uploads.append((.daily, data.name)) }

      case .historical:
        await MainActor.run { uploads.append((.historical, data.name)) }
        signalHistoryStarted.yield()
        if blockHistoryUntilDeadline {
          do {
            try await Task.sleep(nanoseconds: 60 * NSEC_PER_SEC)
          } catch is CancellationError {
            await MainActor.run { historyCancelled = true }
            throw CancellationError()
          }
        }

        throw URLError(.networkConnectionLost)
      }
    }
    let worklistDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let worklist = WorkoutStreamWorklistStore(storage: VitalGistStorage(directoryURL: worklistDirectory))
    let client = VitalHealthKitClient(
      configuration: .init(value: .init()),
      store: store,
      storage: storage,
      vitalClient: backend,
      workoutStreamWorklist: worklist
    )
    let completed: Bool
    if blockHistoryUntilDeadline {
      // The deadline is reached once history has started, however long the daily syncs take.
      completed = await client.syncBackgroundDeliveryBatch(resources, concurrently: false) {
        for await _ in historyStarted {
          return
        }
      }
    } else {
      completed = await client.syncBackgroundDeliveryBatch(resources, concurrently: false, deadline: backgroundSyncDeadline())
    }
    return (completed, uploads, expectedNames, historyCancelled)
  }

  @MainActor
  func testDailyRunsFirstAndPermanentUploadFailuresSkipTheWindow() async throws {
    let previous = AppStateTracker.shared.state.status
    AppStateTracker.shared.transition(to: .background)
    defer { AppStateTracker.shared.transition(to: previous) }

    let storage = VitalHealthKitStorage(storage: .debug)
    let local = state(historicalStageAnchor: Date().addingTimeInterval(-3600))
    try storage.setLocalSyncState(local)
    let resource = VitalHealthKitStore.remapResource(.vitals(.heartRate))
    let cutoff = Date.dateAgo(local.historicalStageAnchor, days: 7)
    let sample = LocalQuantitySample(value: 60, date: cutoff, unit: .bpm)
    let payload = ProcessedResourceData.timeSeries(.heartRate([sample]))

    var reads: [SyncInstruction] = []
    var store = VitalHealthKitStore.debug
    store.authorizationState = { _ in ([.vitals(.heartRate): true], [:], []) }
    store.readResource = { _, instruction, _, _ in
      reads.append(instruction)
      return (payload, [])
    }

    var uploads: [Stage] = []
    var backend = VitalClientProtocol.debug
    backend.post = { data, stage, _, _, _, prioritizedWindow, _, _ in
      switch stage {
      case .daily:
        XCTAssertEqual(data, payload)
        uploads.append(.daily)

      case .historical:
        uploads.append(.historical)
        if prioritizedWindow != nil {
          throw NetworkError(url: nil, headers: [:], statusCode: 422, payload: nil)
        }
      }
    }
    let client = VitalHealthKitClient(
      configuration: .init(value: .init()),
      store: store,
      storage: storage,
      vitalClient: backend
    )

    var failedWindowStorage: VitalHealthKitStorage?
    var recent: HistoricalBackfill?
    for attempt in 1...3 {
      reads.removeAll()
      uploads.removeAll()
      let startedAt = Date()
      await client.sync(resource, [])
      XCTAssertEqual(uploads, [.daily])
      await client.nudgeHistory([])

      XCTAssertEqual(reads.map(\.stage).prefix(2), [.daily, .historical])
      let daily = try XCTUnwrap(reads.first)
      XCTAssertEqual(daily.query.lowerBound, cutoff)
      XCTAssertGreaterThanOrEqual(daily.query.upperBound, startedAt)
      XCTAssertLessThanOrEqual(daily.query.upperBound, Date())
      XCTAssertEqual(uploads.prefix(2), [.daily, .historical])

      if attempt < 3 {
        XCTAssertEqual(reads.count, 2)
        XCTAssertEqual(uploads.count, 2)
        XCTAssertFalse(storage.historicalStageDone(for: resource))

        let saved = try XCTUnwrap(storage.historicalBackfill(for: resource))
        XCTAssertTrue(saved.isRecent)
        XCTAssertEqual(saved.failedAttempts, attempt)
        recent = saved
        if failedWindowStorage == nil {
          let windowStorage = storage.historicalStorage(for: resource, backfill: saved)
          let cursor = StoredAnchor(key: "page", anchor: nil, date: saved.windowStart, vitalAnchors: nil)
          windowStorage.store(entity: cursor)
          failedWindowStorage = windowStorage
        }
        XCTAssertNotNil(failedWindowStorage?.read(key: "page"))
      }
    }

    // The third attempt skipped the recent window, which sent no closing upload,
    // and the pass went on to finish the older history.
    let skipped = try XCTUnwrap(recent)
    XCTAssertTrue(storage.historicalStageDone(for: resource))
    XCTAssertNil(failedWindowStorage?.read(key: "page"))
    XCTAssertTrue(reads.dropFirst(2).allSatisfy { $0.query.upperBound <= skipped.windowStart })
    XCTAssertEqual(storage.historicalPull(for: resource.wrapped.backfillType)?.skippedWindows.count, 1)

    let log = client.syncProgress.backfillTypes[resource.wrapped.backfillType]?.latestHistoricalSync
    XCTAssertEqual(log?.start, skipped.logStart)
    let skipError = log?.statuses.first { $0.errorDetails?.contains("Skipping historical window") == true }
    XCTAssertEqual(skipError?.type, .error)
  }

  func testTransientErrorsAndCancellationDoNotCountTowardSkippingAWindow() async throws {
    let storage = VitalHealthKitStorage(storage: .debug)
    try storage.setLocalSyncState(state())
    let resource = VitalHealthKitStore.remapResource(.body)
    var store = VitalHealthKitStore.debug
    store.authorizationState = { _ in ([.body: true], [:], []) }
    store.readResource = { _, _, _, _ in (nil, []) }

    let transientErrors: [Error] = [
      URLError(.networkConnectionLost),
      CancellationError(),
      NetworkError(url: nil, headers: [:], statusCode: 429, payload: nil),
      NetworkError(url: nil, headers: [:], statusCode: 503, payload: nil),
    ]
    var error = transientErrors[0]
    var backend = VitalClientProtocol.debug
    backend.sdkStartHistoricalStage = { _ in nil }
    backend.post = { _, _, _, _, _, _, _, _ in throw error }
    let client = VitalHealthKitClient(
      configuration: .init(value: .init()),
      store: store,
      storage: storage,
      vitalClient: backend
    )

    for transientError in transientErrors {
      error = transientError
      let completed = try await client.history.syncHistoricalWindows([])
      XCTAssertFalse(completed)
      let saved = try XCTUnwrap(storage.historicalBackfill(for: resource))
      XCTAssertTrue(saved.isRecent)
      XCTAssertEqual(saved.failedAttempts, 0)
    }

    XCTAssertFalse(storage.historicalStageDone(for: resource))
  }

  @MainActor
  func testHistoryDoesNotParkBehindDailyForTheSameResource() async throws {
    let storage = concurrentStorage()
    try storage.setLocalSyncState(state(days: 7))
    let resource = VitalHealthKitStore.remapResource(.body)
    let blocked = ProtectedBox<CancellationAwareContinuation<Void>>()
    var store = VitalHealthKitStore.debug
    store.authorizationState = { _ in ([.body: true], [:], []) }
    store.readResource = { _, instruction, _, _ in
      if instruction.stage == .daily {
        try await withCancellationAwareContinuation { blocked.set(value: $0) }
      }
      return (nil, [])
    }
    var backend = VitalClientProtocol.debug
    backend.sdkStartHistoricalStage = { _ in nil }
    let client = VitalHealthKitClient(
      configuration: .init(value: .init()),
      store: store,
      storage: storage,
      vitalClient: backend
    )

    let daily = Task {
      let outcome = await client.run(resource, [], mode: RollingSyncMode(client: client))
      return outcome.isCompleted
    }
    defer { daily.cancel() }
    await waitUntil { !blocked.isNil() }
    let continuation = try XCTUnwrap(blocked.value)
    let historical = Task { try await client.history.syncHistoricalWindows([]) }
    defer { historical.cancel() }
    await waitUntil { storage.historicalStageDone(for: resource) }

    continuation.resume(returning: ())
    let completed = try await historical.value
    XCTAssertTrue(completed)
    let dailyCompleted = await daily.value
    XCTAssertTrue(dailyCompleted)
  }

  func testDailySyncUsesBoundedRangeWithoutHistoryHandoff() async throws {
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
      backend.sdkStartHistoricalStage = { body in
        return nil
      }
      let client = VitalHealthKitClient(configuration: .init(value: .init()), store: store, storage: storage, vitalClient: backend)
      let completed = try await client.history.syncHistoricalWindows([])
      XCTAssertTrue(completed)
      XCTAssertTrue(daily.isEmpty)
      await client.sync(VitalHealthKitStore.remapResource(.body), [])
      XCTAssertEqual(daily.count, 1)
      let cutoff = max(local.historicalStartDate(for: .body), Date.dateAgo(local.historicalStageAnchor, days: 7))
      XCTAssertEqual(daily.last?.lowerBound, cutoff)
      try storage.setLocalSyncState(state(days: days, ingestionEnd: cutoff.addingTimeInterval(-1)))
      await client.sync(VitalHealthKitStore.remapResource(.body), [])
      XCTAssertEqual(daily.count, 1)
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
      backend.sdkStartHistoricalStage = { _ in nil }
      backend.post = { _, stage, _, _, final, _, _, _ in
        if case let .historical(start, actualEnd) = stage {
          XCTAssertEqual(start, storage.getLocalSyncState()!.historicalStartDate(for: .body))
          XCTAssertEqual(actualEnd, end)
        } else {
          XCTFail("Expected a historical upload")
        }
        if final { finalMarkers += 1 }
      }
      let client = VitalHealthKitClient(configuration: .init(value: .init()), store: store, storage: storage, vitalClient: backend)
      let completed = try await client.history.syncHistoricalWindows([])
      XCTAssertTrue(completed)
      XCTAssertTrue(storage.historicalStageDone(for: resource))
      XCTAssertEqual(finalMarkers, 1)
      await client.sync(resource, [])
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
    backend.sdkStartHistoricalStage = { _ in
      if fail { throw URLError(.networkConnectionLost) }
      return nil
    }
    let client = VitalHealthKitClient(configuration: .init(value: .init()), store: store, storage: storage, vitalClient: backend)
    let failed = try await client.history.syncHistoricalWindows([])
    XCTAssertFalse(failed)
    let saved = try XCTUnwrap(storage.historicalBackfill(for: VitalHealthKitStore.remapResource(.body)))
    fail = false
    let retried = try await client.history.syncHistoricalWindows([])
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
    backend.sdkStartHistoricalStage = { body in
      return nil
    }
    backend.post = { _, _, _, _, _, _, _, _ in if failUpload { throw URLError(.networkConnectionLost) } }
    backend.sdkStateSync = { _ in throw URLError(.networkConnectionLost) }
    let client = VitalHealthKitClient(configuration: .init(value: .init()), store: store, storage: storage, vitalClient: backend)
    let first = try await client.history.syncHistoricalWindows([])
    XCTAssertFalse(first)
    let resource = VitalHealthKitStore.remapResource(.body)
    let saved = try XCTUnwrap(storage.historicalBackfill(for: resource))
    try storage.setLocalSyncState(state(expiresAt: .distantPast))
    await client.sync(resource, [])
    await client.nudgeHistory([])
    XCTAssertEqual(SyncProgressStore.shared.get().backfillTypes[resource.wrapped.backfillType]?.latestSync?.start, saved.logStart)
    try storage.setLocalSyncState(original)
    failUpload = false
    let completed = try await client.history.syncHistoricalWindows([])
    XCTAssertTrue(completed)
    let logs = SyncProgressStore.shared.get().backfillTypes[resource.wrapped.backfillType]?.syncs.filter { $0.start == saved.logStart }
    XCTAssertEqual(logs?.count, 1)
    XCTAssertEqual(logs?.first?.lastStatus, .completed)
  }

  @MainActor
  func testHistoricalPullConflictReregistersTheSameOlderWindow() async throws {
    let previous = AppStateTracker.shared.state.status
    AppStateTracker.shared.transition(to: .background)
    defer { AppStateTracker.shared.transition(to: previous) }

    let storage = VitalHealthKitStorage(storage: .debug)
    try storage.setLocalSyncState(state())
    let resource = VitalHealthKitStore.remapResource(.body)
    let originalID = UUID()
    let replacementID = UUID()

    var queries: [Range<Date>] = []
    var store = VitalHealthKitStore.debug
    store.authorizationState = { _ in ([.body: true], [:], []) }
    store.readResource = { _, instruction, _, _ in
      queries.append(instruction.query)
      return (nil, [])
    }

    var registrations: [UserSDKHistoricalStageBeginBody] = []
    var rejected = false
    var uploads: [(id: UUID?, final: Bool)] = []
    var backend = VitalClientProtocol.debug
    backend.sdkStartHistoricalStage = { body in
      registrations.append(body)
      if registrations.count == 1 {
        return originalID
      }

      return replacementID
    }
    backend.post = { _, _, _, _, final, prioritizedWindow, pullID, _ in
      uploads.append((pullID, final))
      if prioritizedWindow == nil && !rejected {
        rejected = true
        throw historicalConflict("sdk_historical_pull_superseded")
      }
    }
    let client = VitalHealthKitClient(
      configuration: .init(value: .init()),
      store: store,
      storage: storage,
      vitalClient: backend
    )

    let firstPass = try await client.history.syncHistoricalWindows([])
    XCTAssertFalse(firstPass)
    XCTAssertTrue(rejected)
    XCTAssertEqual(registrations.count, 1)
    XCTAssertEqual(uploads.map { $0.id }, [originalID, originalID])
    let pending = try XCTUnwrap(storage.historicalBackfill(for: resource))
    XCTAssertFalse(pending.isRecent)
    XCTAssertNil(storage.historicalPull(for: .body)?.pullID)
    XCTAssertEqual(pending.failedAttempts, 0)
    let rejectedQuery = try XCTUnwrap(queries.last)

    queries.removeAll()
    uploads.removeAll()
    await client.nudgeHistory([])
    XCTAssertEqual(registrations.count, 2)
    XCTAssertTrue(registrations.allSatisfy {
      $0.rangeStart == pending.historyStart && $0.rangeEnd == pending.historyEnd
    })
    XCTAssertEqual(queries.first, rejectedQuery)
    XCTAssertEqual(uploads.last?.id, replacementID)
    XCTAssertTrue(uploads.allSatisfy { $0.id == replacementID })
    XCTAssertEqual(uploads.last?.final, true)
    let completed = try XCTUnwrap(storage.historicalBackfill(for: resource))
    XCTAssertEqual(completed.generation, pending.generation)
    XCTAssertEqual(storage.historicalPull(for: .body)?.pullID, replacementID)
    XCTAssertEqual(completed.failedAttempts, 0)
    XCTAssertTrue(storage.historicalStageDone(for: resource))
  }

  @MainActor
  func testUncodedConflictIsRecoverableAndKeepsRegistration() async throws {
    let previous = AppStateTracker.shared.state.status
    AppStateTracker.shared.transition(to: .background)
    defer { AppStateTracker.shared.transition(to: previous) }

    let storage = VitalHealthKitStorage(storage: .debug)
    try storage.setLocalSyncState(state())
    let resource = VitalHealthKitStore.remapResource(.body)
    let pullID = UUID()

    var store = VitalHealthKitStore.debug
    store.authorizationState = { _ in ([.body: true], [:], []) }
    store.readResource = { _, _, _, _ in (nil, []) }

    var registrations = 0
    var backend = VitalClientProtocol.debug
    backend.sdkStartHistoricalStage = { _ in
      registrations += 1
      return pullID
    }
    backend.post = { _, _, _, _, _, prioritizedWindow, _, _ in
      if prioritizedWindow == nil {
        throw historicalConflict(nil)
      }
    }
    let client = VitalHealthKitClient(
      configuration: .init(value: .init()),
      store: store,
      storage: storage,
      vitalClient: backend
    )

    let finished = try await client.history.syncHistoricalWindows([])
    XCTAssertFalse(finished)
    XCTAssertEqual(registrations, 1)
    let pending = try XCTUnwrap(storage.historicalBackfill(for: resource))
    XCTAssertEqual(storage.historicalPull(for: .body)?.pullID, pullID)
    XCTAssertEqual(pending.failedAttempts, 0)
  }

  // MARK: Sync progress with concurrent lanes

  func testDailyStateIsNotHiddenByHistoricalWindows() {
    let store = SyncProgressStore()
    store.clear()
    let daily = SyncProgress.SyncID(resource: .body, tags: [], start: Date(timeIntervalSinceReferenceDate: 100))
    let history = SyncProgress.SyncID(resource: .body, tags: [.historicalStage], start: Date(timeIntervalSinceReferenceDate: 50))

    store.recordSync(daily, .started)
    store.recordSync(history, .started)
    store.recordSync(daily, .error)
    store.recordSync(history, .completed)

    let resource = store.get().backfillTypes[.body]
    // History updated last, but the daily lane still reports its own failure.
    XCTAssertEqual(resource?.latestSync?.start, history.start)
    XCTAssertEqual(resource?.latestDailySync?.start, daily.start)
    XCTAssertEqual(resource?.latestDailySync?.lastStatus, .error)
    XCTAssertEqual(resource?.latestHistoricalSync?.lastStatus, .completed)
  }

  func testDailySyncFallsBackToTheOnlySyncBeforeTheFirstDailyOne() {
    let store = SyncProgressStore()
    store.clear()
    let legacyHistory = SyncProgress.SyncID(resource: .sleep, tags: [.historicalStage])
    store.recordSync(legacyHistory, .error)

    let resource = store.get().backfillTypes[.sleep]
    XCTAssertEqual(resource?.latestDailySync?.lastStatus, .error)
  }

  func testDailySyncsNeverPurgeHistoricalSyncs() {
    let store = SyncProgressStore()
    store.clear()
    let history = SyncProgress.SyncID(resource: .body, tags: [.historicalStage], start: Date(timeIntervalSinceReferenceDate: 1))
    store.recordSync(history, .started)

    for offset in 0 ..< 3 * maxDailySyncs {
      let daily = SyncProgress.SyncID(resource: .body, tags: [], start: Date(timeIntervalSinceReferenceDate: Double(10 + offset)))
      store.recordSync(daily, .completed)
    }

    let syncs = store.get().backfillTypes[.body]?.syncs ?? []
    let dailyStarts = syncs.filter { !$0.tags.contains(.historicalStage) }.map(\.start)
    XCTAssertEqual(syncs.filter { $0.tags.contains(.historicalStage) }.map(\.start), [history.start])

    // The most recent daily syncs survive.
    XCTAssertEqual(dailyStarts.count, maxDailySyncs + 1)
    XCTAssertEqual(dailyStarts.last, Date(timeIntervalSinceReferenceDate: Double(10 + 3 * maxDailySyncs - 1)))
  }

  func testHistoricalSyncsNeverPurgeDailySyncs() {
    let store = SyncProgressStore()
    store.clear()
    let daily = SyncProgress.SyncID(resource: .body, tags: [], start: Date(timeIntervalSinceReferenceDate: 1))
    store.recordSync(daily, .completed)

    for offset in 0 ..< 3 * maxHistoricalSyncs {
      let history = SyncProgress.SyncID(resource: .body, tags: [.historicalStage], start: Date(timeIntervalSinceReferenceDate: Double(10 + offset)))
      store.recordSync(history, .completed)
    }

    let syncs = store.get().backfillTypes[.body]?.syncs ?? []
    XCTAssertEqual(syncs.filter { !$0.tags.contains(.historicalStage) }.map(\.start), [daily.start])
    XCTAssertEqual(syncs.filter { $0.tags.contains(.historicalStage) }.count, maxHistoricalSyncs + 1)
  }

  func testLongRunningHistoricalSyncKeepsBoundedStatuses() {
    let store = SyncProgressStore()
    store.clear()
    let history = SyncProgress.SyncID(resource: .body, tags: [.historicalStage], start: Date(timeIntervalSinceReferenceDate: 50))

    store.recordSync(history, .started)
    for _ in 0 ..< 500 {
      store.recordSync(history, .readChunk)
      store.recordSync(history, .uploadedChunk, dataCount: 1)
    }
    store.recordSync(history, .completed)

    let sync = store.get().backfillTypes[.body]?.latestHistoricalSync
    XCTAssertEqual(sync?.statuses.count, maxStatusesPerSync + 1)
    XCTAssertEqual(sync?.statuses.first?.type, .started)
    XCTAssertEqual(sync?.lastStatus, .completed)
    XCTAssertEqual(sync?.dataCount, 500)
  }

  // MARK: Irrecoverable failures
  // Only a failure that repeats on every retry of the same window may skip it.

  func testRecoverableFailuresNeverSkipAWindow() async throws {
    let recoverable: [Error] = [
      HKError(HKError.Code(rawValue: 7)!),
      HKError(.errorAuthorizationNotDetermined),
      HKError(.errorHealthDataUnavailable),
      HKError(.errorDatabaseInaccessible),
      NetworkError(url: nil, headers: [:], statusCode: 401, payload: nil),
      NetworkError(url: nil, headers: [:], statusCode: 403, payload: nil),
      NetworkError(url: nil, headers: [:], statusCode: 404, payload: nil),
      historicalConflict(nil),
      NetworkError(url: nil, headers: [:], statusCode: 429, payload: nil),
      NetworkError(url: nil, headers: [:], statusCode: 503, payload: nil),
      URLError(.notConnectedToInternet),
      NSError(domain: "unknown", code: 1),
    ]

    for error in recoverable {
      let label = String(describing: error)
      let (client, storage, fail) = try windowFailureClient(error)
      let resource = VitalHealthKitStore.remapResource(.body)
      let pending = try XCTUnwrap(storage.historicalBackfill(for: resource))

      for _ in 1...4 {
        let finished = try await client.history.syncHistoricalWindows([])
        XCTAssertFalse(finished, label)
      }

      // The window waits for the next opportunity instead of being abandoned.
      let waiting = try XCTUnwrap(storage.historicalBackfill(for: resource))
      XCTAssertEqual(waiting.windowEnd, pending.windowEnd, label)
      XCTAssertEqual(waiting.failedAttempts, 0, label)

      fail.set(value: false)
      let finished = try await client.history.syncHistoricalWindows([])
      XCTAssertTrue(finished, label)
      XCTAssertTrue(storage.historicalStageDone(for: resource), label)
    }
  }

  func testIrrecoverableFailuresSkipTheWindowAfterThreeAttempts() async throws {
    let irrecoverable: [Error] = [
      NetworkError(url: nil, headers: [:], statusCode: 400, payload: nil),
      NetworkError(url: nil, headers: [:], statusCode: 413, payload: nil),
      NetworkError(url: nil, headers: [:], statusCode: 422, payload: nil),
      HKError(.errorInvalidArgument),
      EncodingError.invalidValue(Double.nan, .init(codingPath: [], debugDescription: "NaN")),
    ]

    for error in irrecoverable {
      let label = String(describing: error)
      let (client, storage, _) = try windowFailureClient(error)
      let resource = VitalHealthKitStore.remapResource(.body)
      let pending = try XCTUnwrap(storage.historicalBackfill(for: resource))

      for attempt in 1...2 {
        _ = try await client.history.syncHistoricalWindows([])
        let failing = try XCTUnwrap(storage.historicalBackfill(for: resource))
        XCTAssertEqual(failing.windowEnd, pending.windowEnd, label)
        XCTAssertEqual(failing.failedAttempts, attempt, label)
      }

      _ = try await client.history.syncHistoricalWindows([])
      let next = try XCTUnwrap(storage.historicalBackfill(for: resource))
      XCTAssertEqual(next.windowEnd, pending.windowStart, label)

      // The pass went on to the next window, which failed once so far.
      XCTAssertEqual(next.failedAttempts, 1, label)
    }
  }

  /// A backfill whose windows fail with `error` until `fail` is cleared.
  private func windowFailureClient(
    _ error: Error,
    resource: VitalResource = .body,
    days: Int = 90,
    pullID: UUID? = UUID(),
    registrationError: Error? = nil,
    read: @escaping () -> Void = {},
    upload: @escaping (HistoricalUpload) throws -> Void = { _ in }
  ) throws -> (VitalHealthKitClient, VitalHealthKitStorage, ProtectedBox<Bool>) {
    let local = state(days: days)
    let storage = VitalHealthKitStorage(storage: .debug)
    try storage.setLocalSyncState(local)
    let fail = ProtectedBox(value: true)

    var store = VitalHealthKitStore.debug
    store.authorizationState = { _ in ([resource: true], [:], []) }
    store.readResource = { _, _, _, _ in
      read()
      if fail.value == true {
        throw error
      }

      return (nil, [])
    }

    var backend = VitalClientProtocol.debug
    backend.sdkStartHistoricalStage = { _ in
      if let registrationError {
        throw registrationError
      }

      return pullID
    }
    backend.post = { data, stage, _, _, final, prioritizedWindow, pullID, skippedWindows in
      try upload(
        HistoricalUpload(
          data: data,
          stage: stage,
          final: final,
          marker: prioritizedWindow,
          pullID: pullID,
          skippedWindows: skippedWindows
        )
      )
    }

    let client = VitalHealthKitClient(
      configuration: .init(value: .init()),
      store: store,
      storage: storage,
      vitalClient: backend
    )

    // Create the backfill without running a window.
    let remapped = VitalHealthKitStore.remapResource(resource)
    let historyResource = HistoricalBackfill.pullResource(for: resource)
    let backfill = try XCTUnwrap(HistoricalBackfill.make(state: local, resource: historyResource, permissions: []))
    try storage.setHistoricalBackfill(backfill, for: remapped)
    return (client, storage, fail)
  }

  // MARK: Skipped windows are reported on the final upload

  func testSkippedWindowIsReportedOnTheFinalUpload() async throws {
    let pullID = UUID()
    var uploads: [HistoricalUpload] = []
    let (client, storage, fail) = try windowFailureClient(
      NetworkError(url: nil, headers: [:], statusCode: 422, payload: Data("bad sample".utf8)),
      pullID: pullID,
      upload: { uploads.append($0) }
    )
    let resource = VitalHealthKitStore.remapResource(.body)
    let recent = try XCTUnwrap(storage.historicalBackfill(for: resource))
    XCTAssertTrue(recent.isRecent)
    XCTAssertFalse(recent.isFinal)

    for _ in 1...3 {
      _ = try await client.history.syncHistoricalWindows([])
    }

    // The skipped recent window never sends its success marker, which would announce
    // the recent window as ready without its data. Skipped windows wait for the final upload.
    XCTAssertTrue(uploads.isEmpty)

    let advanced = try XCTUnwrap(storage.historicalBackfill(for: resource))
    XCTAssertEqual(advanced.windowEnd, recent.windowStart)
    XCTAssertNil(advanced.skippedFailure)

    fail.set(value: false)
    _ = try await client.history.syncHistoricalWindows([])
    XCTAssertTrue(storage.historicalStageDone(for: resource))

    XCTAssertTrue(uploads.allSatisfy { $0.marker == nil })
    let final = try XCTUnwrap(uploads.last)
    XCTAssertTrue(final.final)
    XCTAssertEqual(final.pullID, pullID)
    let skipped = try XCTUnwrap(final.skippedWindows)
    XCTAssertEqual(skipped.count, 1)
    XCTAssertEqual(skipped.first?.startDate, recent.windowStart)
    XCTAssertEqual(skipped.first?.endDate, recent.windowEnd)
    XCTAssertEqual(skipped.first?.errorType, "http_422")
    XCTAssertEqual(skipped.first?.errorDetails.isEmpty, false)

    // Only the final upload carries them.
    XCTAssertTrue(uploads.dropLast().allSatisfy { $0.skippedWindows == nil })
  }

  func testSkippedOldestWindowSendsAnEmptyFinalUploadWithTheSkippedWindows() async throws {
    var uploads: [HistoricalUpload] = []
    let (client, storage, _) = try windowFailureClient(
      HKError(.errorInvalidArgument),
      days: 20,
      upload: { uploads.append($0) }
    )
    let resource = VitalHealthKitStore.remapResource(.body)
    let only = try XCTUnwrap(storage.historicalBackfill(for: resource))
    XCTAssertTrue(only.isFinal)

    for _ in 1...3 {
      _ = try await client.history.syncHistoricalWindows([])
    }

    XCTAssertEqual(uploads.map(\.final), [true])
    XCTAssertEqual(uploads.first?.data, .summary(.body(BodyPatch(timeZones: [:]))))
    XCTAssertNil(uploads.first?.marker)
    XCTAssertEqual(uploads.first?.skippedWindows?.map(\.errorType), ["sdk_read_error"])
    XCTAssertTrue(storage.historicalStageDone(for: resource))
  }

  func testSkippedMiddleWindowAdvancesWithoutAnUpload() async throws {
    var uploads: [HistoricalUpload] = []
    let (client, storage, fail) = try windowFailureClient(
      NetworkError(url: nil, headers: [:], statusCode: 400, payload: nil),
      days: 120,
      upload: { uploads.append($0) }
    )
    let resource = VitalHealthKitStore.remapResource(.body)

    // Run only the recent window.
    fail.set(value: false)
    let recent = try XCTUnwrap(storage.historicalBackfill(for: resource))
    let mode = HistoricalWindowMode(client: client, backfill: recent, reportsProgress: true)
    _ = await client.run(resource, [], mode: mode)
    let middle = try XCTUnwrap(storage.historicalBackfill(for: resource))
    XCTAssertEqual(middle.windowEnd, recent.windowStart)
    XCTAssertFalse(middle.isRecent)
    XCTAssertFalse(middle.isFinal)
    let uploadsBeforeSkip = uploads.count

    fail.set(value: true)
    for _ in 1...3 {
      _ = try await client.history.syncHistoricalWindows([])
    }

    XCTAssertEqual(uploads.count, uploadsBeforeSkip)
    let advanced = try XCTUnwrap(storage.historicalBackfill(for: resource))
    XCTAssertEqual(advanced.windowEnd, middle.windowStart)
    XCTAssertEqual(storage.historicalPull(for: .body)?.skippedWindows.map(\.endDate), [middle.windowEnd])
  }

  func testSkippedWindowsSurviveReRegistration() async throws {
    var uploads: [HistoricalUpload] = []
    let (client, storage, fail) = try windowFailureClient(
      NetworkError(url: nil, headers: [:], statusCode: 413, payload: nil),
      upload: { uploads.append($0) }
    )
    let resource = VitalHealthKitStore.remapResource(.body)
    for _ in 1...3 {
      _ = try await client.history.syncHistoricalWindows([])
    }

    let before = try XCTUnwrap(storage.historicalPull(for: .body))
    XCTAssertEqual(before.skippedWindows.count, 1)

    // The backend rejected our pull: the next window registers again with a new key.
    let backfill = try XCTUnwrap(storage.historicalBackfill(for: resource))
    let mode = HistoricalWindowMode(client: client, backfill: backfill, reportsProgress: true)
    try mode.forgetPullID(for: resource)

    fail.set(value: false)
    _ = try await client.history.syncHistoricalWindows([])

    let after = try XCTUnwrap(storage.historicalPull(for: .body))
    XCTAssertNotEqual(after.idempotencyKey, before.idempotencyKey)
    XCTAssertNotNil(after.pullID)
    XCTAssertEqual(after.skippedWindows, before.skippedWindows)
    XCTAssertEqual(uploads.last?.final, true)
    XCTAssertEqual(uploads.last?.skippedWindows, before.skippedWindows)
  }

  func testSkippedWindowsAreNotSentWithoutATrackedPull() async throws {
    var uploads: [HistoricalUpload] = []
    let (client, storage, _) = try windowFailureClient(
      HKError(.errorInvalidArgument),
      days: 20,
      pullID: nil,
      upload: { uploads.append($0) }
    )
    for _ in 1...3 {
      _ = try await client.history.syncHistoricalWindows([])
    }

    XCTAssertEqual(uploads.map(\.final), [true])
    XCTAssertNil(uploads.first?.skippedWindows)
    XCTAssertTrue(storage.historicalStageDone(for: VitalHealthKitStore.remapResource(.body)))
  }

  func testFailedClosingUploadRetriesOnlyTheUpload() async throws {
    var uploadAttempts = 0
    var reads = 0
    let (client, storage, _) = try windowFailureClient(
      EncodingError.invalidValue(Double.nan, .init(codingPath: [], debugDescription: "NaN")),
      days: 20,
      read: { reads += 1 },
      upload: { _ in
        uploadAttempts += 1
        if uploadAttempts == 1 {
          throw URLError(.notConnectedToInternet)
        }
      }
    )
    let resource = VitalHealthKitStore.remapResource(.body)
    let skipped = try XCTUnwrap(storage.historicalBackfill(for: resource))
    XCTAssertTrue(skipped.isFinal)

    for _ in 1...3 {
      _ = try await client.history.syncHistoricalWindows([])
    }

    // The closing upload failed, so the window waits as skipped instead of advancing silently.
    let pending = try XCTUnwrap(storage.historicalBackfill(for: resource))
    XCTAssertEqual(pending.windowEnd, skipped.windowEnd)
    XCTAssertEqual(pending.skippedFailure?.errorType, "encoding")
    XCTAssertEqual(reads, 3)

    _ = try await client.history.syncHistoricalWindows([])
    XCTAssertEqual(uploadAttempts, 2)
    XCTAssertTrue(storage.historicalStageDone(for: resource))

    // Retrying the upload did not read the skipped window again, nor record it twice.
    XCTAssertEqual(reads, 3)
    XCTAssertEqual(storage.historicalPull(for: .body)?.skippedWindows.count, 1)
  }

  func testSkippedStreamWindowDropsTheWorkoutsThatFailedIt() async throws {
    let worklist = WorkoutStreamWorklistStore.shared
    await worklist.remove(worklist.snapshot(lane: .history).map(\.id), lane: .history)
    let poisoned = WorkoutPatch.Workout(
      id: UUID(),
      startDate: Date(timeIntervalSince1970: 1_700_000_000),
      endDate: Date(timeIntervalSince1970: 1_700_003_600),
      movingTime: 3_600,
      sourceBundle: "com.example.workouts",
      productType: "Watch",
      sport: "running",
      calories: 500,
      distance: 10_000
    )
    await worklist.enqueue([poisoned], lane: .history)

    var uploads: [HistoricalUpload] = []
    let (client, storage, _) = try windowFailureClient(
      EncodingError.invalidValue(Double.nan, .init(codingPath: [], debugDescription: "NaN")),
      resource: .workoutStream,
      days: 20,
      upload: { uploads.append($0) }
    )

    for _ in 1...3 {
      _ = try await client.history.syncHistoricalWindows([])
    }

    XCTAssertEqual(uploads.count, 1)
    XCTAssertEqual(uploads.first?.data, .summary(.workoutStream(WorkoutStreamPatch(workouts: []))))
    let remaining = await worklist.snapshot(lane: .history)
    XCTAssertTrue(remaining.isEmpty)

    // Recorded on the shared workouts pull.
    XCTAssertEqual(storage.historicalPull(for: .workouts)?.skippedWindows.count, 1)
  }

  func testRegistrationFailuresNeverSkipAWindow() async throws {
    // Status codes that would skip the window if its payload were rejected.
    for statusCode in [400, 413, 422] {
      var reads = 0
      var uploads = 0
      let (client, storage, fail) = try windowFailureClient(
        HKError(.errorInvalidArgument),
        registrationError: NetworkError(url: nil, headers: [:], statusCode: statusCode, payload: nil),
        read: { reads += 1 },
        upload: { _ in uploads += 1 }
      )
      fail.set(value: false)
      let resource = VitalHealthKitStore.remapResource(.body)
      let pending = try XCTUnwrap(storage.historicalBackfill(for: resource))

      for _ in 1...4 {
        _ = try await client.history.syncHistoricalWindows([])
      }

      let label = "HTTP \(statusCode)"
      let unchanged = try XCTUnwrap(storage.historicalBackfill(for: resource))
      XCTAssertEqual(unchanged.windowEnd, pending.windowEnd, label)
      XCTAssertEqual(unchanged.failedAttempts, 0, label)
      XCTAssertNil(unchanged.skippedFailure, label)
      XCTAssertEqual(reads, 0, label)
      XCTAssertEqual(uploads, 0, label)
      XCTAssertEqual(storage.historicalPull(for: .body)?.skippedWindows ?? [], [], label)
    }
  }

  func testSkippedWindowLetsThePassContinue() async throws {
    var reads = 0
    let (client, storage, _) = try windowFailureClient(
      NetworkError(url: nil, headers: [:], statusCode: 422, payload: nil),
      read: { reads += 1 }
    )
    let resource = VitalHealthKitStore.remapResource(.body)
    let recent = try XCTUnwrap(storage.historicalBackfill(for: resource))

    for _ in 1...3 {
      _ = try await client.history.syncHistoricalWindows([])
    }

    // The third pass skipped the recent window, then went on to read the next window.
    XCTAssertEqual(reads, 4)
    let next = try XCTUnwrap(storage.historicalBackfill(for: resource))
    XCTAssertEqual(next.windowEnd, recent.windowStart)
    XCTAssertEqual(next.failedAttempts, 1)
  }

  func testRestartedBackfillForgetsItsSkippedWindows() async throws {
    let (client, storage, fail) = try windowFailureClient(
      NetworkError(url: nil, headers: [:], statusCode: 422, payload: nil)
    )
    let resource = VitalHealthKitStore.remapResource(.body)
    for _ in 1...3 {
      _ = try await client.history.syncHistoricalWindows([])
    }
    XCTAssertEqual(storage.historicalPull(for: .body)?.skippedWindows.count, 1)

    // Granted permissions changed: the backfill restarts from the recent window.
    let local = try XCTUnwrap(storage.getLocalSyncState())
    let previous = try XCTUnwrap(
      HistoricalBackfill.make(state: local, resource: .body, permissions: ["previously granted"])
    )
    try storage.setHistoricalBackfill(previous, for: resource)

    fail.set(value: false)
    _ = try await client.history.syncHistoricalWindows([])

    XCTAssertTrue(storage.historicalStageDone(for: resource))
    XCTAssertEqual(storage.historicalPull(for: .body)?.skippedWindows, [])
  }

  // MARK: An emptied history range closes its pull

  /// A registered, unfinished pull whose history range then becomes empty.
  private func abandonedPullClient(
    pullID: UUID,
    upload: @escaping (HistoricalUpload) throws -> Void
  ) async throws -> (VitalHealthKitClient, VitalHealthKitStorage, HistoricalBackfill) {
    let (client, storage, _) = try windowFailureClient(
      URLError(.notConnectedToInternet),
      pullID: pullID,
      upload: upload
    )
    let resource = VitalHealthKitStore.remapResource(.body)

    // Registers the pull, then fails to read the window.
    _ = try await client.history.syncHistoricalWindows([])
    let backfill = try XCTUnwrap(storage.historicalBackfill(for: resource))
    XCTAssertEqual(storage.historicalPull(for: .body)?.pullID, pullID)

    let local = try XCTUnwrap(storage.getLocalSyncState())
    try storage.setLocalSyncState(state(ingestionStart: local.historicalEndDate))
    return (client, storage, backfill)
  }

  func testEmptiedHistoryRangeSendsTheFinalUploadOnTheOldPull() async throws {
    let pullID = UUID()
    var uploads: [HistoricalUpload] = []
    let (client, storage, backfill) = try await abandonedPullClient(pullID: pullID) { uploads.append($0) }
    let skipped = SDKSkippedWindow(
      startDate: backfill.windowStart,
      endDate: backfill.windowEnd,
      errorType: "http_422",
      errorDetails: "bad sample"
    )
    var pull = try XCTUnwrap(storage.historicalPull(for: .body))
    pull.skippedWindows = [skipped]
    try storage.setHistoricalPull(pull, for: .body)

    _ = try await client.history.syncHistoricalWindows([])

    XCTAssertEqual(uploads.count, 1)
    let final = try XCTUnwrap(uploads.first)
    XCTAssertTrue(final.final)
    XCTAssertNil(final.marker)
    XCTAssertEqual(final.pullID, pullID)
    XCTAssertEqual(final.skippedWindows, [skipped])
    XCTAssertEqual(final.data, .summary(.body(BodyPatch(timeZones: [:]))))
    guard case let .historical(start, end) = final.stage else {
      return XCTFail("Expected a historical upload")
    }
    XCTAssertEqual(start, backfill.historyStart)
    XCTAssertEqual(end, backfill.historyEnd)

    let resource = VitalHealthKitStore.remapResource(.body)
    XCTAssertTrue(storage.historicalStageDone(for: resource))
    XCTAssertNil(try storage.historicalBackfill(for: resource))
    XCTAssertNil(storage.historicalPull(for: .body))
  }

  func testEmptiedHistoryRangeRetriesItsFinalUploadUntilSettled() async throws {
    var attempts = 0
    let (client, storage, _) = try await abandonedPullClient(pullID: UUID()) { upload in
      attempts += 1
      XCTAssertNil(upload.skippedWindows)
      switch attempts {
      case 1:
        throw URLError(.notConnectedToInternet)
      default:
        // The pull was already replaced: drop it without registering again.
        throw historicalConflict("sdk_historical_pull_superseded")
      }
    }
    let resource = VitalHealthKitStore.remapResource(.body)

    _ = try await client.history.syncHistoricalWindows([])
    XCTAssertEqual(attempts, 1)
    XCTAssertFalse(storage.historicalStageDone(for: resource))
    XCTAssertNotNil(try storage.historicalBackfill(for: resource))

    _ = try await client.history.syncHistoricalWindows([])
    XCTAssertEqual(attempts, 2)
    XCTAssertTrue(storage.historicalStageDone(for: resource))
    XCTAssertNil(storage.historicalPull(for: .body))

    _ = try await client.history.syncHistoricalWindows([])
    XCTAssertEqual(attempts, 2)
  }

  func testEmptyHistoryRangeWithoutABackfillSendsNothing() async throws {
    var uploads = 0
    let (client, storage, _) = try windowFailureClient(URLError(.notConnectedToInternet)) { _ in uploads += 1 }
    let resource = VitalHealthKitStore.remapResource(.body)
    storage.clearHistoricalBackfill(for: resource)
    let local = try XCTUnwrap(storage.getLocalSyncState())
    try storage.setLocalSyncState(state(ingestionStart: local.historicalEndDate))

    _ = try await client.history.syncHistoricalWindows([])

    XCTAssertEqual(uploads, 0)
    XCTAssertTrue(storage.historicalStageDone(for: resource))
  }

  func testEveryHistoricalResourceHasAnEmptyHistoricalPayload() {
    for resource in VitalResource.all {
      let remapped = VitalHealthKitStore.remapResource(resource).wrapped
      guard remapped != .profile else {
        continue
      }

      let payload = HistoricalWindowMode.emptyHistoricalPayload(for: remapped)
      XCTAssertNotNil(payload, "\(remapped)")
      XCTAssertEqual(payload?.dataCount, 0, "\(remapped)")
    }
  }

  func testPullFromBeforeSkippedWindowsDecodes() throws {
    let legacy = Data("""
    {"historyStart": 0, "historyEnd": 86400, "idempotencyKey": "\(UUID().uuidString)"}
    """.utf8)
    let pull = try JSONDecoder().decode(HistoricalPull.self, from: legacy)
    XCTAssertEqual(pull.skippedWindows, [])
  }

  func testSkippedWindowsEncodeAndTruncateDetails() throws {
    let longDetails = String(repeating: "é", count: 2_000)
    let skippedWindow = SDKSkippedWindow(
      startDate: Date(timeIntervalSince1970: 0),
      endDate: Date(timeIntervalSince1970: 86_400),
      errorType: "http_422",
      errorDetails: longDetails
    )
    XCTAssertEqual(skippedWindow.errorDetails.unicodeScalars.count, SDKSkippedWindow.maxErrorDetailsLength)

    let payload = TaggedPayload(
      stage: .historical(start: Date(timeIntervalSince1970: 0), end: Date(timeIntervalSince1970: 86_400)),
      timeZone: TimeZone(identifier: "UTC")!,
      data: VitalAnyEncodable([String]()),
      prioritizedWindow: nil,
      historicalPullID: nil,
      skippedWindows: [skippedWindow]
    )
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    encoder.dateEncodingStrategy = .iso8601
    let json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(payload)) as? [String: Any])
    XCTAssertNil(json["failed_window"])
    let encoded = try XCTUnwrap(json["skipped_windows"] as? [[String: Any]])
    XCTAssertEqual(encoded.count, 1)
    XCTAssertEqual(Set(encoded[0].keys), ["start_date", "end_date", "error_type", "error_details"])
    XCTAssertEqual(encoded[0]["error_type"] as? String, "http_422")
  }

  // MARK: Shared workouts pull
  // `.workout` and `.workoutStream` report to one `workouts` pull, and streams close it out.
  // See `HistoricalBackfill.pullResource(for:)`.

  func testEmptyWorkoutHistoryIsClosedOutByStreams() async throws {
    let storage = VitalHealthKitStorage(storage: .debug)
    try storage.setLocalSyncState(state())
    let pullID = UUID()
    var registrations: [UserSDKHistoricalStageBeginBody] = []
    var uploads: [WorkoutPullUpload] = []
    let client = workoutPullClient(
      storage: storage,
      authorized: [.workout, .workoutStream],
      register: { body in
        registrations.append(body)
        return pullID
      },
      upload: { uploads.append($0) }
    )

    let finished = try await client.history.syncHistoricalWindows([])
    XCTAssertTrue(finished)

    let workouts = uploads.filter { !$0.isStream }
    let streams = uploads.filter(\.isStream)
    XCTAssertGreaterThan(workouts.count, 1)

    // Every stream window uploads, even with an empty worklist.
    XCTAssertEqual(streams.count, workouts.count)

    // Workouts never close the pull while streams are enabled.
    XCTAssertTrue(workouts.allSatisfy { $0.marker?.done != true && !$0.final })

    // Streams send `done` once, and the final upload is the last one.
    XCTAssertEqual(streams.filter { $0.marker?.done == true }.count, 1)
    XCTAssertEqual(streams.filter(\.final).count, 1)
    XCTAssertEqual(uploads.last?.isStream, true)
    XCTAssertEqual(uploads.last?.final, true)

    // One registration, one ID on every upload, and the pull is closed.
    XCTAssertEqual(registrations.count, 1)
    XCTAssertEqual(registrations.first?.backfillType, .workouts)
    XCTAssertEqual(registrations.first?.idempotencyKey, storage.historicalPull(for: .workouts)?.idempotencyKey)
    XCTAssertTrue(uploads.allSatisfy { $0.pullID == pullID })
    XCTAssertTrue(storage.historicalStageDone(for: VitalHealthKitStore.remapResource(.workout)))
    XCTAssertTrue(storage.historicalStageDone(for: VitalHealthKitStore.remapResource(.workoutStream)))
  }

  func testStreamWindowsNeverRunBeforeTheirWorkoutWindow() async throws {
    let storage = VitalHealthKitStorage(storage: .debug)
    try storage.setLocalSyncState(state())
    var reads: [(resource: VitalResource, windowEnd: Date)] = []
    let client = workoutPullClient(
      storage: storage,
      authorized: [.workout, .workoutStream],
      read: { resource, query in reads.append((resource, query.upperBound)) }
    )

    let finished = try await client.history.syncHistoricalWindows([])
    XCTAssertTrue(finished)

    let streamReads = reads.enumerated().filter { $0.element.resource == .workoutStream }
    XCTAssertGreaterThan(streamReads.count, 1)
    for (index, read) in streamReads {
      // The workouts of a window are enqueued before that window's streams drain them.
      let workoutIndex = reads.firstIndex { $0.resource == .workout && $0.windowEnd == read.windowEnd }
      XCTAssertNotNil(workoutIndex)
      XCTAssertLessThan(workoutIndex ?? .max, index)
    }
  }

  func testFailedWorkoutWindowHoldsBackItsStreams() async throws {
    let storage = VitalHealthKitStorage(storage: .debug)
    try storage.setLocalSyncState(state())
    var failWorkouts = true
    var reads: [VitalResource] = []
    var uploads: [WorkoutPullUpload] = []
    let client = workoutPullClient(
      storage: storage,
      authorized: [.workout, .workoutStream],
      read: { resource, _ in
        reads.append(resource)
        if resource == .workout && failWorkouts {
          throw URLError(.networkConnectionLost)
        }
      },
      upload: { uploads.append($0) }
    )

    let blocked = try await client.history.syncHistoricalWindows([])
    XCTAssertFalse(blocked)
    XCTAssertEqual(reads, [.workout])
    XCTAssertTrue(uploads.isEmpty)

    failWorkouts = false
    let finished = try await client.history.syncHistoricalWindows([])
    XCTAssertTrue(finished)
    XCTAssertEqual(reads.dropFirst().first, .workout)
    XCTAssertEqual(uploads.filter(\.final).count, 1)
    XCTAssertEqual(uploads.last?.isStream, true)
  }

  func testLaterRegistrationReusesTheStoredKey() async throws {
    let local = state()
    let storage = VitalHealthKitStorage(storage: .debug)
    try storage.setLocalSyncState(local)

    // e.g. the streams sent the final upload while the connection was paused, and a
    // restarted workout lane now registers. The same key returns the same pull, never a reset one.
    let range = try XCTUnwrap(HistoricalBackfill.make(state: local, resource: .workout, permissions: []))
    let stored = HistoricalPull(historyStart: range.historyStart, historyEnd: range.historyEnd)
    try storage.setHistoricalPull(stored, for: .workouts)

    let pullID = UUID()
    var keys: [UUID] = []
    var uploads: [WorkoutPullUpload] = []
    let client = workoutPullClient(
      storage: storage,
      authorized: [.workout],
      register: { body in
        // The windowed path always registers a tracked pull.
        XCTAssertNotNil(body.idempotencyKey)
        if let key = body.idempotencyKey {
          keys.append(key)
        }
        return pullID
      },
      upload: { uploads.append($0) }
    )

    let finished = try await client.history.syncHistoricalWindows([])
    XCTAssertTrue(finished)
    XCTAssertEqual(keys, [stored.idempotencyKey])
    XCTAssertTrue(uploads.allSatisfy { $0.pullID == pullID })
    XCTAssertEqual(storage.historicalPull(for: .workouts)?.idempotencyKey, stored.idempotencyKey)
  }

  func testCodedConflictsRegisterAgainWithANewKey() async throws {
    for errorType in ["sdk_historical_pull_superseded", "sdk_historical_stage_not_registered", "idempotency_key_conflicted"] {
      let storage = VitalHealthKitStorage(storage: .debug)
      try storage.setLocalSyncState(state())
      var keys: [UUID] = []
      var rejected = false
      var uploads: [WorkoutPullUpload] = []
      let client = workoutPullClient(
        storage: storage,
        authorized: [.workout],
        register: { body in
          // The windowed path always registers a tracked pull.
          XCTAssertNotNil(body.idempotencyKey)
          if let key = body.idempotencyKey {
            keys.append(key)
          }
          return UUID()
        },
        upload: { upload in
          uploads.append(upload)
          if !rejected {
            rejected = true
            throw historicalConflict(errorType)
          }
        }
      )

      let firstPass = try await client.history.syncHistoricalWindows([])
      XCTAssertFalse(firstPass, errorType)
      let secondPass = try await client.history.syncHistoricalWindows([])
      XCTAssertTrue(secondPass, errorType)
      XCTAssertEqual(keys.count, 2, errorType)
      XCTAssertNotEqual(keys.first, keys.last, errorType)
      XCTAssertEqual(storage.historicalPull(for: .workouts)?.idempotencyKey, keys.last, errorType)

      // A coded conflict is transient: it never counts toward skipping the window.
      XCTAssertEqual(uploads.filter(\.final).count, 1, errorType)
    }
  }

  func testSupersededPullIsReplacedForBothWorkoutsAndStreams() async throws {
    let storage = VitalHealthKitStorage(storage: .debug)
    try storage.setLocalSyncState(state())
    let originalID = UUID()
    let replacementID = UUID()
    var registrations = 0
    var keys: [UUID] = []
    var rejected = false
    var uploads: [WorkoutPullUpload] = []
    let client = workoutPullClient(
      storage: storage,
      authorized: [.workout, .workoutStream],
      register: { body in
        registrations += 1
        // The windowed path always registers a tracked pull.
        XCTAssertNotNil(body.idempotencyKey)
        if let key = body.idempotencyKey {
          keys.append(key)
        }
        return registrations == 1 ? originalID : replacementID
      },
      upload: { upload in
        uploads.append(upload)
        if !rejected {
          rejected = true
          throw historicalConflict("sdk_historical_pull_superseded")
        }
      }
    )

    let firstPass = try await client.history.syncHistoricalWindows([])
    XCTAssertFalse(firstPass)
    XCTAssertNil(storage.historicalPull(for: .workouts)?.pullID)

    uploads.removeAll()
    let secondPass = try await client.history.syncHistoricalWindows([])
    XCTAssertTrue(secondPass)
    XCTAssertEqual(registrations, 2)
    // Another registration took the pull over, so we take it back with a new key.
    XCTAssertNotEqual(keys[0], keys[1])
    XCTAssertTrue(uploads.contains { $0.isStream })
    XCTAssertTrue(uploads.allSatisfy { $0.pullID == replacementID })
    XCTAssertEqual(storage.historicalPull(for: .workouts)?.pullID, replacementID)
  }

  func testWorkoutsCloseOutTheirOwnPullWithoutStreams() async throws {
    let storage = VitalHealthKitStorage(storage: .debug)
    try storage.setLocalSyncState(state())
    var uploads: [WorkoutPullUpload] = []
    let client = workoutPullClient(
      storage: storage,
      authorized: [.workout],
      upload: { uploads.append($0) }
    )

    let finished = try await client.history.syncHistoricalWindows([])
    XCTAssertTrue(finished)
    XCTAssertFalse(uploads.contains { $0.isStream })
    XCTAssertEqual(uploads.filter { $0.marker?.done == true }.count, 1)
    XCTAssertEqual(uploads.filter(\.final).count, 1)
    XCTAssertEqual(uploads.last?.final, true)
  }

  /// A client whose workouts and workout streams read nothing, like an empty HealthKit store.
  private func workoutPullClient(
    storage: VitalHealthKitStorage,
    authorized: [VitalResource],
    read: @escaping (VitalResource, Range<Date>) throws -> Void = { _, _ in },
    register: @escaping (UserSDKHistoricalStageBeginBody) -> UUID? = { _ in UUID() },
    upload: @escaping (WorkoutPullUpload) throws -> Void = { _ in }
  ) -> VitalHealthKitClient {
    var store = VitalHealthKitStore.debug
    store.authorizationState = { _ in
      (Dictionary(uniqueKeysWithValues: authorized.map { ($0, true) }), [:], [])
    }
    store.readResource = { resource, instruction, _, _ in
      try read(resource.wrapped, instruction.query)
      if resource.wrapped == .workout {
        return (.summary(.workout(WorkoutPatch(workouts: []))), [])
      }

      return (nil, [])
    }

    var backend = VitalClientProtocol.debug
    backend.sdkStartHistoricalStage = { body in
      register(body)
    }
    backend.post = { data, _, _, _, final, prioritizedWindow, pullID, _ in
      var isStream = false
      if case .summary(.workoutStream) = data {
        isStream = true
      }

      try upload(
        WorkoutPullUpload(isStream: isStream, final: final, marker: prioritizedWindow, pullID: pullID)
      )
    }

    return VitalHealthKitClient(
      configuration: .init(value: .init()),
      store: store,
      storage: storage,
      vitalClient: backend
    )
  }

  func testStateFromOlderSDKStaysOnTheUntrackedLegacyPath() throws {
    // SDK 1.9.1 persisted LocalSyncState without `sampleQueryHistory`.
    let encoded = try JSONEncoder().encode(state(modern: true))
    var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    legacy.removeValue(forKey: "sampleQueryHistory")
    let data = try JSONSerialization.data(withJSONObject: legacy)

    let decoded = try JSONDecoder().decode(LocalSyncState.self, from: data)
    XCTAssertFalse(decoded.sampleQueryHistory)
    XCTAssertNil(HistoricalBackfill.make(state: decoded, resource: .workout, permissions: []))
  }

  func testRegistrationBodyEncodesIdempotencyKey() throws {
    let key = UUID()
    let body = UserSDKHistoricalStageBeginBody(
      rangeStart: Date(timeIntervalSince1970: 0),
      rangeEnd: Date(timeIntervalSince1970: 86_400),
      backfillType: .workouts,
      idempotencyKey: key
    )
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(body)) as? [String: Any])
    XCTAssertEqual(json["idempotency_key"] as? String, key.uuidString)
    XCTAssertNil(json["supports_historical_progress"])

    let untracked = UserSDKHistoricalStageBeginBody(
      rangeStart: Date(timeIntervalSince1970: 0),
      rangeEnd: Date(timeIntervalSince1970: 86_400),
      backfillType: .workouts,
      idempotencyKey: nil
    )
    let untrackedJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(untracked)) as? [String: Any])
    XCTAssertFalse(untrackedJSON.keys.contains("idempotency_key"))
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
    backend.sdkStartHistoricalStage = { _ in nil }
    let client = VitalHealthKitClient(configuration: .init(value: .init()), store: store, storage: storage, vitalClient: backend)
    let first = try await client.history.syncHistoricalWindows([])
    XCTAssertFalse(first)
    XCTAssertEqual(bodyAttempts, 1)
    XCTAssertFalse(storage.historicalStageDone(for: VitalHealthKitStore.remapResource(.body)))
    XCTAssertTrue(storage.historicalStageDone(for: VitalHealthKitStore.remapResource(.vitals(.heartRate))))
    failBody = false
    let retried = try await client.history.syncHistoricalWindows([])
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
    backend.sdkStartHistoricalStage = { _ in nil }
    let client = VitalHealthKitClient(configuration: .init(value: .init()), store: store, storage: storage, vitalClient: backend)
    let completed = try await client.history.syncHistoricalWindows([])
    XCTAssertTrue(completed)
    await client.sync(VitalHealthKitStore.remapResource(.sleep), [])
    XCTAssertTrue(contexts.contains { $0.0 == .historical })
    XCTAssertTrue(contexts.contains { $0.0 == .daily })
    XCTAssertTrue(contexts.allSatisfy { $0.1 == permittedStart ..< permittedEnd })
  }

  func testEmptyRevalidatedHistoryClearsPendingStateWithoutDailyHandoff() async throws {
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
      backend.sdkStartHistoricalStage = { _ in
        registrations += 1
        return nil
      }
      backend.post = { _, _, _, _, _, _, _, _ in uploads += 1 }
      let client = VitalHealthKitClient(
        configuration: .init(value: .init()),
        store: store,
        storage: storage,
        vitalClient: backend
      )
      let completed = try await client.history.syncHistoricalWindows([])
      XCTAssertTrue(completed)
      XCTAssertTrue(reads.isEmpty)
      XCTAssertEqual(registrations, 0)
      XCTAssertEqual(uploads, 0)
      XCTAssertNil(try storage.historicalBackfill(for: resource))
      XCTAssertFalse(storage.dump().keys.contains { $0.hasPrefix("history/") })
      XCTAssertTrue(storage.historicalStageDone(for: resource))

      await client.sync(resource, [])
      XCTAssertEqual(reads, [.daily])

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
    backend.sdkStartHistoricalStage = { _ in
      XCTFail("Expected no historical stage registration")
      return nil
    }
    backend.post = { data, stage, _, _, _, _, _, _ in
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
    await client.sync(resource, [])
    let historyCompleted = try await client.history.syncHistoricalWindows([])
    XCTAssertTrue(historyCompleted)
    XCTAssertEqual(dailyQueries, [start ..< end])
    XCTAssertEqual(uploads, [payload])
    XCTAssertNil(try storage.historicalBackfill(for: resource))
    XCTAssertTrue(storage.historicalStageDone(for: resource))
  }

  func testWorkoutDailySyncRunsDespiteStreamHistoryFailure() async throws {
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
      backend.sdkStartHistoricalStage = { _ in nil }
      let client = VitalHealthKitClient(
        configuration: .init(value: .init()),
        store: store,
        storage: storage,
        vitalClient: backend
      )
      let completed = try await client.history.syncHistoricalWindows([])
      XCTAssertTrue(storage.historicalStageDone(for: workout))
      let streamDone = storage.historicalStageDone(for: workoutStream)
      XCTAssertEqual(dailyWorkouts, 0)
      if emptyDomain {
        XCTAssertTrue(completed)
        XCTAssertTrue(streamDone)
        XCTAssertTrue(streamAttempts.isEmpty)
      } else {
        XCTAssertFalse(completed)
        XCTAssertFalse(streamDone)
        XCTAssertEqual(streamAttempts, [.historical])
      }

      await client.run(workout, [], mode: RollingSyncMode(client: client))
      XCTAssertEqual(dailyWorkouts, 1)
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
    var dailyReads = 0
    var store = VitalHealthKitStore.debug
    store.authorizationState = { _ in ([.body: true], [:], []) }
    store.readResource = { _, instruction, _, _ in
      if instruction.stage == .daily {
        await MainActor.run { dailyReads += 1 }
        return (nil, [])
      }

      let firstRead = await MainActor.run { reads += 1; return reads == 1 }
      if firstRead {
        try await withCancellationAwareContinuation { blocked.set(value: $0) }
      }
      return (nil, [])
    }
    var backend = VitalClientProtocol.debug
    var recent = 0
    backend.post = { _, _, _, _, _, prioritizedWindow, _, _ in
      if prioritizedWindow?.done == true {
        await MainActor.run { recent += 1 }
      }
    }
    let client = VitalHealthKitClient(configuration: .init(value: .init()), store: store, storage: storage, vitalClient: backend)
    await client.sync(resource, [.healthKit])
    await client.nudgeHistory([.healthKit])
    await waitUntil { !blocked.isNil() }
    XCTAssertFalse(storage.historicalStageDone(for: resource))
    await client.sync(resource, [.healthKit])
    await client.nudgeHistory([.healthKit])
    XCTAssertEqual(reads, 1)
    XCTAssertEqual(dailyReads, 2)
    let continuation = try XCTUnwrap(blocked.clean())
    continuation.resume(returning: ())
    await waitUntil { storage.historicalStageDone(for: resource) }
    XCTAssertEqual(recent, 1)
    try await Task.sleep(nanoseconds: 50_000_000)
    let afterCompletion = reads
    client.history.appStateDidChange()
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
    backend.post = { _, _, _, _, isFinal, prioritizedWindow, _, _ in
      if isFinal { final += 1 }
      if prioritizedWindow?.done == true {
        recent += 1
      }
    }
    let client = VitalHealthKitClient(configuration: .init(value: .init()), store: store, storage: storage, vitalClient: backend)
    await client.sync(resource, [.healthKit])
    await client.nudgeHistory([.healthKit])
    await waitUntil { blocked.value == true }
    let checkpoint = try XCTUnwrap(storage.historicalBackfill(for: resource))
    AppStateTracker.shared.transition(to: .background)
    client.history.appStateDidChange()
    // The background budget is real time. Allow for a slow runner on top of it.
    await waitUntil(timeout: backgroundSyncBudget + 30) { cancelled.value == true }
    XCTAssertFalse(storage.historicalStageDone(for: resource))
    XCTAssertEqual(try storage.historicalBackfill(for: resource)?.windowEnd, checkpoint.windowEnd)
    XCTAssertEqual(recent, 1)
    AppStateTracker.shared.transition(to: .foreground)
    client.history.appStateDidChange()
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
    backend.sdkStartHistoricalStage = { body in
      // Legacy history stays untracked, so its workout streams are not held to a pull's range.
      XCTAssertNil(body.idempotencyKey)
      return nil
    }
    backend.post = { _, _, _, _, final, prioritizedWindow, pullID, _ in
      XCTAssertTrue(final)
      XCTAssertNil(prioritizedWindow)
      XCTAssertNil(pullID)
    }
    let client = VitalHealthKitClient(configuration: .init(value: .init()), store: store, storage: storage, vitalClient: backend)
    client.history.appStateDidChange()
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
    store.disableAllBackgroundDelivery = {
      disabling.set(value: true)
      try? await withCancellationAwareContinuation { unblockReset.set(value: $0) }
    }
    var backend = VitalClientProtocol.debug
    backend.sdkStartHistoricalStage = { _ in nil }
    let client = VitalHealthKitClient(configuration: .init(value: .init()), store: store, storage: storage, vitalClient: backend)
    XCTAssertTrue(client.history.resumeForegroundHistoricalSync([.healthKit]))
    AppStateTracker.shared.transition(to: .terminating)
    client.history.appStateDidChange()
    let reset = Task { await client.resetAutoSync() }
    await waitUntil { disabling.value == true && unblockReset.value != nil }
    AppStateTracker.shared.transition(to: .foreground)
    let before = reads
    client.history.appStateDidChange()
    try await Task.sleep(nanoseconds: 50_000_000)
    XCTAssertEqual(reads, before)
    unblockReset.value?.resume(returning: ())
    await reset.value
    XCTAssertNil(storage.getLocalSyncState())
    try storage.setLocalSyncState(state())
    client.history.appStateDidChange()
    await waitUntil { storage.historicalStageDone(for: resource) }
  }
}

private func historicalConflict(_ errorType: String?) -> NetworkError {
  var body: [String: String] = ["detail": "Historical pull conflict"]
  body["error_type"] = errorType
  let payload = try! JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
  return NetworkError(url: nil, headers: [:], statusCode: 409, payload: payload)
}

private struct WorkoutPullUpload {
  let isStream: Bool
  let final: Bool
  let marker: SDKPrioritizedWindow?
  let pullID: UUID?
}

private struct HistoricalUpload {
  let data: ProcessedResourceData
  let stage: TaggedPayload.Stage
  let final: Bool
  let marker: SDKPrioritizedWindow?
  let pullID: UUID?
  let skippedWindows: [SDKSkippedWindow]?
}
