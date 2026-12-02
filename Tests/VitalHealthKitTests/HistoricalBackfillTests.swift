import XCTest
import HealthKit
@_spi(VitalSDKInternals) @testable import VitalHealthKit
@_spi(VitalSDKInternals) @testable import VitalCore

final class HistoricalBackfillTests: XCTestCase {
  func state(days: Int = 90, modern: Bool = true, expiresAt: Date = .distantFuture, ingestionStart: Date = .distantPast, ingestionEnd: Date? = nil) -> LocalSyncState {
    let end = ISO8601DateFormatter().date(from: "2026-11-27T12:00:00Z")!
    var state = LocalSyncState(status: .active, historicalStageAnchor: end, defaultDaysToBackfill: days,
      teamDataPullPreferences: nil, ingestionStart: ingestionStart, ingestionEnd: ingestionEnd,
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

  func testSchedulingRecentAcrossResourcesBeforeOlderAndOneHistoricalLog() async throws {
    let storage = VitalHealthKitStorage(storage: .debug)
    let local = state()
    try storage.setLocalSyncState(local)
    var store = VitalHealthKitStore.debug
    store.authorizationState = { _ in ([.body: true, .vitals(.heartRate): true], [:], []) }
    var windows: [(VitalResource, Range<Date>)] = []
    store.readResource = { resource, instruction, _, _ in
      windows.append((resource.wrapped, instruction.query))
      return resource.wrapped == .body ? (nil, []) : (.timeSeries(.heartRate([])), [])
    }
    var backend = VitalClientProtocol.debug
    var uploads: [(Bool, SDKHistoricalChunk?)] = []
    backend.post = { _, _, _, _, final, metadata in uploads.append((final, metadata)) }
    backend.sdkStartHistoricalStage = { body in XCTAssertTrue(body.supportsHistoricalProgress) }
    let client = VitalHealthKitClient(configuration: .init(value: .init()), store: store, storage: storage, vitalClient: backend)
    let completed = try await client.syncHistoricalWindows([])
    XCTAssertTrue(completed)
    XCTAssertEqual(windows.prefix(2).map { $0.1.upperBound }, [local.historicalEndDate, local.historicalEndDate])
    XCTAssertEqual(Set(windows.prefix(2).map { $0.0 }).count, 2)
    XCTAssertEqual(uploads.filter { $0.1?.isLastBatch == true }.count, 2)
    XCTAssertEqual(uploads.filter { $0.0 }.count, 2)
    for resource in [VitalResource.body, .vitals(.heartRate)] {
      let saved = try XCTUnwrap(storage.historicalBackfill(for: VitalHealthKitStore.remapResource(resource)))
      let logs = SyncProgressStore.shared.get().backfillTypes[resource.backfillType]?.syncs.filter { $0.start == saved.logStart }
      XCTAssertEqual(logs?.count, 1)
      XCTAssertEqual(logs?.first?.lastStatus, .completed)
    }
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
    let failed = try await client.syncHistoricalWindows([])
    XCTAssertFalse(failed)
    let resource = VitalHealthKitStore.remapResource(.body)
    let saved = try XCTUnwrap(storage.historicalBackfill(for: resource))
    XCTAssertEqual(saved.windowEnd, saved.historyEnd)
    XCTAssertFalse(storage.historicalStageDone(for: resource))
    fail = false
    let retried = try await client.syncHistoricalWindows([])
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
    let failed = try await client.syncHistoricalWindows([])
    XCTAssertFalse(failed)
    XCTAssertEqual(uploads.count, 1)
    XCTAssertFalse(uploads[0].0)
    XCTAssertFalse(uploads[0].1)
    failStream = false
    let retried = try await client.syncHistoricalWindows([])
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
    let result = try await client.syncHistoricalWindows([])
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
    let storage = VitalHealthKitStorage(storage: .debug)
    let local = state()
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
    let completed = try await client.syncHistoricalWindows([])
    XCTAssertTrue(completed)
    XCTAssertEqual(daily.count, 1)
    XCTAssertEqual(daily.first?.lowerBound, Date.dateAgo(local.historicalStageAnchor, days: 30))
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
    let failed = try await client.syncHistoricalWindows([])
    XCTAssertFalse(failed)
    let saved = try XCTUnwrap(storage.historicalBackfill(for: VitalHealthKitStore.remapResource(.body)))
    fail = false
    let retried = try await client.syncHistoricalWindows([])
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
    let first = try await client.syncHistoricalWindows([])
    XCTAssertFalse(first)
    let resource = VitalHealthKitStore.remapResource(.body)
    let saved = try XCTUnwrap(storage.historicalBackfill(for: resource))
    try storage.setLocalSyncState(state(expiresAt: .distantPast))
    await client.sync(resource, [])
    XCTAssertEqual(SyncProgressStore.shared.get().backfillTypes[resource.wrapped.backfillType]?.latestSync?.start, saved.logStart)
    try storage.setLocalSyncState(original)
    failUpload = false
    let completed = try await client.syncHistoricalWindows([])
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
    let first = try await client.syncHistoricalWindows([])
    XCTAssertFalse(first)
    XCTAssertEqual(bodyAttempts, 1)
    XCTAssertFalse(storage.historicalStageDone(for: VitalHealthKitStore.remapResource(.body)))
    XCTAssertTrue(storage.historicalStageDone(for: VitalHealthKitStore.remapResource(.vitals(.heartRate))))
    failBody = false
    let retried = try await client.syncHistoricalWindows([])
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
    let completed = try await client.syncHistoricalWindows([])
    XCTAssertTrue(completed)
    XCTAssertTrue(contexts.contains { $0.0 == .historical })
    XCTAssertTrue(contexts.contains { $0.0 == .daily })
    XCTAssertTrue(contexts.allSatisfy { $0.1 == permittedStart ..< permittedEnd })
  }

  func testEmptyRevalidatedHistoryClearsPendingStateWithoutUploadAndCanRecover() async throws {
    for hasSavedWindow in [false, true] {
      let storage = VitalHealthKitStorage(storage: .debug)
      let resource = VitalHealthKitStore.remapResource(.body)
      if hasSavedWindow {
        let saved = try XCTUnwrap(HistoricalBackfill.make(state: state(), resource: .body, permissions: []))
        try storage.setHistoricalBackfill(saved, for: resource)
        storage.historicalStorage(for: resource, backfill: saved).store(entity: StoredAnchor(key: "page", anchor: nil, date: saved.windowStart, vitalAnchors: nil))
      }
      try storage.setLocalSyncState(state(ingestionStart: state().historicalEndDate.addingTimeInterval(1)))
      var store = VitalHealthKitStore.debug
      store.authorizationState = { _ in ([.body: true], [:], []) }
      var reads = 0
      store.readResource = { _, _, _, _ in reads += 1; return (nil, []) }
      var backend = VitalClientProtocol.debug
      var registrations = 0
      var uploads = 0
      backend.sdkStartHistoricalStage = { _ in registrations += 1 }
      backend.post = { _, _, _, _, _, _ in uploads += 1 }
      let client = VitalHealthKitClient(configuration: .init(value: .init()), store: store, storage: storage, vitalClient: backend)
      let empty = try await client.syncHistoricalWindows([])
      XCTAssertFalse(empty)
      XCTAssertEqual(reads, 0)
      XCTAssertEqual(registrations, 0)
      XCTAssertEqual(uploads, 0)
      XCTAssertNil(try storage.historicalBackfill(for: resource))
      XCTAssertFalse(storage.dump().keys.contains { $0.hasPrefix("history/") })
      XCTAssertFalse(storage.historicalStageDone(for: resource))
      try storage.setLocalSyncState(state())
      let retried = try await client.syncHistoricalWindows([])
      XCTAssertTrue(retried)
      XCTAssertTrue(storage.historicalStageDone(for: resource))
    }
  }
  func testFailedFinalStreamsDoNotStartWorkoutDailyFollowup() async throws {
    for emptyDomain in [false, true] {
      let storage = VitalHealthKitStorage(storage: .debug)
      try storage.setLocalSyncState(state(days: 7, ingestionStart: emptyDomain ? state().historicalEndDate.addingTimeInterval(1) : .distantPast))
      if emptyDomain { storage.markHistoricalStageDone(for: VitalHealthKitStore.remapResource(.workout)) }
      var store = VitalHealthKitStore.debug
      store.authorizationState = { _ in ([.workout: true, .workoutStream: true], [:], []) }
      var dailyWorkouts = 0
      var streamAttempts = 0
      store.readResource = { resource, instruction, _, _ in
        if resource.wrapped == .workoutStream {
          streamAttempts += 1
          throw URLError(.networkConnectionLost)
        }
        if instruction.stage == .daily { dailyWorkouts += 1 }
        return (.summary(.workout(WorkoutPatch(workouts: []))), [])
      }
      var backend = VitalClientProtocol.debug
      backend.sdkStartHistoricalStage = { _ in }
      let client = VitalHealthKitClient(configuration: .init(value: .init()), store: store, storage: storage, vitalClient: backend)
      let completed = try await client.syncHistoricalWindows([])
      XCTAssertFalse(completed)
      XCTAssertTrue(storage.historicalStageDone(for: VitalHealthKitStore.remapResource(.workout)))
      XCTAssertFalse(storage.historicalStageDone(for: VitalHealthKitStore.remapResource(.workoutStream)))
      XCTAssertEqual(streamAttempts, emptyDomain ? 0 : 1)
      XCTAssertEqual(dailyWorkouts, 0)
    }
  }
}
