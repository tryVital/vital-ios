@_spi(VitalSDKInternals) @testable import VitalCore
@_spi(VitalSDKInternals) @testable import VitalHealthKit
import Foundation
import XCTest

final class WorkoutStreamArchiveTests: XCTestCase {
  private var testDirectory: URL!

  override func setUpWithError() throws {
    testDirectory = FileManager.default.temporaryDirectory
      .appendingPathComponent("workout-stream-archive-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: testDirectory, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    try FileManager.default.removeItem(at: testDirectory)
  }

  func testWorklistDiagnosticSnapshotContainsPendingItems() async throws {
    let storageURL = testDirectory.appendingPathComponent("gist", isDirectory: true)
    let store = WorkoutStreamWorklistStore(storage: VitalGistStorage(directoryURL: storageURL))
    let workoutID = UUID()
    await store.enqueue([workout(id: workoutID)], lane: .rolling)

    let snapshotURL = testDirectory.appendingPathComponent("archive/worklist.json")
    try await store.writeDiagnosticSnapshot(to: snapshotURL)

    let object = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(contentsOf: snapshotURL)) as? [String: Any]
    )
    let items = try XCTUnwrap(object["items"] as? [[String: Any]])
    XCTAssertEqual(items.count, 1)
    XCTAssertEqual(items.first?["id"] as? String, workoutID.uuidString)
  }

  func testStreamUploadsOnlyIncludeWorkoutsFromTheirLane() async throws {
    let storageURL = testDirectory.appendingPathComponent("gist", isDirectory: true)
    let worklist = WorkoutStreamWorklistStore(storage: VitalGistStorage(directoryURL: storageURL))
    let rollingID = UUID()
    let historicalID = UUID()
    let sharedID = UUID()
    await worklist.enqueue([workout(id: rollingID), workout(id: sharedID)], lane: .rolling)
    await worklist.enqueue([workout(id: historicalID), workout(id: sharedID)], lane: .history)

    let anchor = Date(timeIntervalSince1970: 1_700_003_600)
    let state = LocalSyncState(
      status: .active,
      historicalStageAnchor: anchor,
      defaultDaysToBackfill: 90,
      teamDataPullPreferences: nil,
      ingestionStart: .distantPast,
      ingestionEnd: anchor.addingTimeInterval(3600),
      perDeviceActivityTS: false,
      expiresAt: .distantFuture,
      reportingInterval: nil,
      params: .default,
      sampleQueryHistory: true
    )
    let storage = VitalHealthKitStorage(storage: .debug)
    try storage.setLocalSyncState(state)
    let resource = VitalHealthKitStore.remapResource(.workoutStream)
    let backfill = try XCTUnwrap(HistoricalBackfill.make(state: state, resource: .workout, permissions: []))
    try storage.setHistoricalBackfill(backfill, for: resource)

    var store = VitalHealthKitStore.debug
    store.readResource = { _, _, _, options in
      let items = await worklist.snapshot(lane: options.workoutStreamLane)
      let attachments = items.map { item in
        WorkoutStreamPatch.StreamAttachment(
          id: item.id,
          startDate: item.startDate,
          endDate: item.endDate,
          sourceBundle: item.sourceBundle,
          productType: item.productType,
          sport: item.sport,
          metadata: item.metadata,
          stream: ManualWorkoutStream(components: [:])
        )
      }
      return (.summary(.workoutStream(WorkoutStreamPatch(workouts: attachments))), [])
    }

    var rollingUploads: [UUID] = []
    var historicalUploads: [UUID] = []
    var backend = VitalClientProtocol.debug
    backend.sdkStartHistoricalStage = { _ in nil }
    backend.post = { data, stage, _, _, _, prioritizedWindow, _ in
      guard case let .summary(.workoutStream(patch)) = data else {
        XCTFail("Expected a workout stream upload")
        return
      }

      switch stage {
      case .daily:
        XCTAssertNil(prioritizedWindow)
        rollingUploads.append(contentsOf: patch.workouts.map(\.id))

      case .historical:
        XCTAssertNotNil(prioritizedWindow)
        historicalUploads.append(contentsOf: patch.workouts.map(\.id))
      }
    }
    let client = VitalHealthKitClient(
      configuration: .init(value: .init()),
      store: store,
      storage: storage,
      vitalClient: backend,
      workoutStreamWorklist: worklist
    )

    let mode = HistoricalWindowMode(client: client, backfill: backfill, reportsProgress: true)
    let historical = await client.run(resource, [], mode: mode)
    XCTAssertTrue(historical.isCompleted)
    XCTAssertEqual(historicalUploads, [historicalID, sharedID])
    let remaining = await worklist.snapshot()
    XCTAssertEqual(remaining.map(\.id), [rollingID, sharedID])

    await worklist.enqueue([workout(id: historicalID), workout(id: sharedID)], lane: .history)
    let rolling = await client.run(resource, [], mode: RollingSyncMode(client: client))
    XCTAssertTrue(rolling.isCompleted)
    XCTAssertEqual(rollingUploads, [rollingID, sharedID])
    let pending = await worklist.snapshot()
    XCTAssertEqual(pending.map(\.id), [historicalID, sharedID])
    XCTAssertTrue(pending.allSatisfy { $0.lane == .history })
  }

  func testLegacyWorklistItemIsAvailableOnlyToRollingSync() async throws {
    let storageURL = testDirectory.appendingPathComponent("gist", isDirectory: true)
    try FileManager.default.createDirectory(at: storageURL, withIntermediateDirectories: true)
    let id = UUID()
    let item = try XCTUnwrap(WorkoutStreamWorkItem(workout(id: id), lane: .rolling))
    let encoded = try JSONEncoder().encode(item)
    var itemJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    itemJSON.removeValue(forKey: "lane")
    let legacyWorklist = try JSONSerialization.data(withJSONObject: ["items": [itemJSON]])
    try legacyWorklist.write(to: storageURL.appendingPathComponent("vital_workout_stream_worklist.json"))

    let worklist = WorkoutStreamWorklistStore(storage: VitalGistStorage(directoryURL: storageURL))
    let historical = await worklist.snapshot(lane: .history)
    XCTAssertTrue(historical.isEmpty)
    let rolling = await worklist.snapshot(lane: .rolling)
    XCTAssertEqual(rolling, [item])
    await worklist.complete([id], lane: .rolling)
    let remaining = await worklist.snapshot()
    XCTAssertTrue(remaining.isEmpty)
  }

  func testReplacingAWorklistSessionPreservesTheOtherLanesSession() async throws {
    let staging = WorkoutStreamStagingStore(rootDirectoryURL: testDirectory)
    let id = UUID()
    let rollingItem = try XCTUnwrap(WorkoutStreamWorkItem(workout(id: id), lane: .rolling))
    let historicalItem = try XCTUnwrap(WorkoutStreamWorkItem(workout(id: id), lane: .history))
    let rolling = try await staging.prepareWorklistSession(
      queue: [rollingItem],
      lane: .rolling,
      componentPlanFingerprint: "plan"
    )
    try await staging.appendWorkItem(session: rolling, workoutID: id)
    let rollingManifest = testDirectory.appendingPathComponent(rolling.id).appendingPathComponent("manifest.json")
    var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: rollingManifest)) as? [String: Any])
    legacy.removeValue(forKey: "worklistLane")
    try JSONSerialization.data(withJSONObject: legacy).write(to: rollingManifest)

    let historical = try await staging.prepareWorklistSession(
      queue: [historicalItem],
      lane: .history,
      componentPlanFingerprint: "plan"
    )
    XCTAssertNotEqual(historical.id, rolling.id)
    try await staging.appendWorkItem(session: historical, workoutID: id)
    let resumedRolling = try await staging.prepareWorklistSession(
      queue: [rollingItem],
      lane: .rolling,
      componentPlanFingerprint: "plan"
    )
    XCTAssertEqual(resumedRolling.id, rolling.id)

    let replacement = try await staging.prepareWorklistSession(
      queue: [rollingItem],
      lane: .rolling,
      componentPlanFingerprint: "new plan"
    )
    XCTAssertNotEqual(replacement.id, rolling.id)
    XCTAssertFalse(FileManager.default.fileExists(atPath: rollingManifest.path))
    let resumedHistory = try await staging.prepareWorklistSession(
      queue: [historicalItem],
      lane: .history,
      componentPlanFingerprint: "plan"
    )
    XCTAssertEqual(resumedHistory.id, historical.id)
    let historicalIDs = try await staging.workItemIDs(session: resumedHistory)
    XCTAssertEqual(historicalIDs, [id])
  }

  func testStagingDiagnosticSnapshotCopiesArtifacts() async throws {
    let sourceURL = testDirectory.appendingPathComponent("source", isDirectory: true)
    let sessionURL = sourceURL.appendingPathComponent("worklist-session", isDirectory: true)
    let pagesURL = sessionURL.appendingPathComponent("pages", isDirectory: true)
    try FileManager.default.createDirectory(at: pagesURL, withIntermediateDirectories: true)
    try Data("manifest".utf8).write(
      to: sessionURL.appendingPathComponent("manifest.json", isDirectory: false)
    )
    try Data("page".utf8).write(
      to: pagesURL.appendingPathComponent("page.json", isDirectory: false)
    )

    let store = WorkoutStreamStagingStore(rootDirectoryURL: sourceURL)
    let snapshotURL = testDirectory.appendingPathComponent("archive/staging", isDirectory: true)
    try await store.writeDiagnosticSnapshot(to: snapshotURL)

    XCTAssertEqual(
      try Data(contentsOf: snapshotURL.appendingPathComponent("worklist-session/manifest.json")),
      Data("manifest".utf8)
    )
    XCTAssertEqual(
      try Data(contentsOf: snapshotURL.appendingPathComponent("worklist-session/pages/page.json")),
      Data("page".utf8)
    )
  }

  private func workout(id: UUID) -> WorkoutPatch.Workout {
    WorkoutPatch.Workout(
      id: id,
      startDate: Date(timeIntervalSince1970: 1_700_000_000),
      endDate: Date(timeIntervalSince1970: 1_700_003_600),
      movingTime: 3_600,
      sourceBundle: "com.example.workouts",
      productType: "Watch",
      sport: "running",
      calories: 500,
      distance: 10_000
    )
  }
}
