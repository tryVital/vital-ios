import XCTest
import HealthKit
@_spi(VitalSDKInternals) @testable import VitalCore
@testable import VitalHealthKit

final class BackgroundDeliveryTests: XCTestCase {
  static let params = UserSDKHealthKitParams(
    queryChunkSizesBackground: .init(
      timeseries: 2500, electrocardiogram: 1, workout: 1, sleep: 0, activityTimeseries: 2500
    ),
    queryChunkSizesForeground: .init(
      timeseries: 10000, electrocardiogram: 4, workout: 5, sleep: 0, activityTimeseries: 10000
    ),
    workoutStream: true,
    workoutHeartRate: true
  )

  func testSyncStateDecodesBackgroundFrequencies() throws {
    let decoder = makeClient(environment: .sandbox(.us)).configuration.decoder
    let cases: [(String, [BackfillType: BackgroundSyncFrequency])] = [
      (
        #"{"status":"active","background_sync_frequency":{"heartrate":"hourly","calories_active":"daily"}}"#,
        [.heartrate: .hourly, .caloriesActive: .daily]
      ),
      (
        #"{"status":"active","background_sync_frequency":{"steps":"weekly","sleep":42,"workouts":null,"glucose":"daily"}}"#,
        [.glucose: .daily]
      ),
      (
        #"{"status":"active","background_sync_frequency":{"some_future_resource":"hourly","heartrate":"daily"}}"#,
        [BackfillType(rawValue: "some_future_resource"): .hourly, .heartrate: .daily]
      ),
      (#"{"status":"active","background_sync_frequency":{}}"#, [:]),
      (#"{"status":"active","background_sync_frequency":null}"#, [:]),
      (#"{"status":"active"}"#, [:]),
      (#"{"status":"active","background_sync_frequency":"hourly"}"#, [:]),
      (#"{"status":"active","background_sync_frequency":["hourly"]}"#, [:]),
    ]

    for (json, expected) in cases {
      let response = try decoder.decode(UserSDKSyncStateResponse.self, from: Data(json.utf8))
      XCTAssertEqual(response.status, .active, json)
      XCTAssertEqual(response.backgroundSyncFrequency?.values ?? [:], expected, json)
    }
  }

  func testLocalSyncStateBackgroundFrequenciesRoundTripAndOldStatesDecode() throws {
    let old = """
      {
        "status": "active",
        "historicalStageAnchor": 0,
        "defaultDaysToBackfill": 90,
        "ingestionStart": 0,
        "perDeviceActivityTS": false,
        "expiresAt": 3600
      }
      """
    let oldState = try JSONDecoder().decode(LocalSyncState.self, from: Data(old.utf8))
    XCTAssertEqual(oldState.status, .active)
    XCTAssertEqual(oldState.backgroundSyncFrequencies.values, [:])

    let storage = VitalHealthKitStorage(storage: .debug)
    try storage.setLocalSyncState(LocalSyncState(
      status: .active, historicalStageAnchor: Date(), defaultDaysToBackfill: 90,
      teamDataPullPreferences: nil, ingestionStart: .distantPast, ingestionEnd: nil,
      perDeviceActivityTS: false, expiresAt: .distantFuture, reportingInterval: nil,
      params: Self.params,
      backgroundSyncFrequencies: .init([.heartrate: .hourly, .caloriesActive: .daily])
    ))
    XCTAssertEqual(
      storage.getLocalSyncState()?.backgroundSyncFrequencies.values,
      [.heartrate: .hourly, .caloriesActive: .daily]
    )
  }

  func testSharedSampleTypeUsesMostFrequentResource() {
    let storage = VitalHealthKitStorage(storage: .debug)
    let client = VitalHealthKitClient(store: .debug, storage: storage, vitalClient: .debug)
    let type = HKQuantityType.quantityType(forIdentifier: .basalBodyTemperature)!
    let temperature = VitalHealthKitStore.remapResource(.basalBodyTemperature)
    let cycle = VitalHealthKitStore.remapResource(.menstrualCycle)

    // An unconfigured resource does not count, so the configured one throttles the shared type.
    XCTAssertEqual(client.desiredBackgroundDeliveryFrequency(
      for: type, activeResources: [temperature, cycle],
      configuredFrequencies: .init([.basalBodyTemperature: .daily])
    ), .daily)

    // No active resource is configured.
    XCTAssertEqual(client.desiredBackgroundDeliveryFrequency(
      for: type, activeResources: [temperature, cycle],
      configuredFrequencies: .init()
    ), .immediate)

    XCTAssertEqual(client.desiredBackgroundDeliveryFrequency(
      for: type, activeResources: [temperature, cycle],
      configuredFrequencies: .init([.basalBodyTemperature: .daily, .menstrualCycle: .hourly])
    ), .hourly)

    // Only active resources count.
    XCTAssertEqual(client.desiredBackgroundDeliveryFrequency(
      for: type, activeResources: [temperature],
      configuredFrequencies: .init([.basalBodyTemperature: .daily])
    ), .daily)
  }

  func testSupplementaryTypesFollowTheirOwnResource() {
    let storage = VitalHealthKitStorage(storage: .debug)
    let client = VitalHealthKitClient(store: .debug, storage: storage, vitalClient: .debug)
    let heartRate = HKQuantityType.quantityType(forIdentifier: .heartRate)!
    let active: Set<RemappedVitalResource> = [
      VitalHealthKitStore.remapResource(.activity),
      VitalHealthKitStore.remapResource(.workout),
      VitalHealthKitStore.remapResource(.vitals(.heartRate)),
    ]

    // Activity and workouts read heart rate as a supplementary type, so their frequencies do not
    // throttle it.
    XCTAssertEqual(client.desiredBackgroundDeliveryFrequency(
      for: heartRate, activeResources: active,
      configuredFrequencies: .init([.activity: .daily, .workouts: .daily])
    ), .immediate)

    XCTAssertEqual(client.desiredBackgroundDeliveryFrequency(
      for: heartRate, activeResources: active,
      configuredFrequencies: .init([.activity: .daily, .heartrate: .hourly])
    ), .hourly)

    // Throttling heart rate does not throttle workouts.
    XCTAssertEqual(client.desiredBackgroundDeliveryFrequency(
      for: HKSampleType.workoutType(), activeResources: active,
      configuredFrequencies: .init([.heartrate: .daily])
    ), .immediate)
  }

  func testDesiredFrequencyDependsOnResourceEntry() {
    let storage = VitalHealthKitStorage(storage: .debug)
    let client = VitalHealthKitClient(store: .debug, storage: storage, vitalClient: .debug)
    let type = HKQuantityType.quantityType(forIdentifier: .heartRate)!
    let resource = VitalHealthKitStore.remapResource(.vitals(.heartRate))
    let configured = BackgroundSyncFrequencies([.heartrate: .daily])

    XCTAssertEqual(client.desiredBackgroundDeliveryFrequency(
      for: type, activeResources: [resource], configuredFrequencies: configured
    ), .daily)
    XCTAssertEqual(client.desiredBackgroundDeliveryFrequency(
      for: type, activeResources: [resource], configuredFrequencies: .init()
    ), .immediate)
    XCTAssertEqual(client.desiredBackgroundDeliveryFrequency(
      for: type, activeResources: [resource], configuredFrequencies: .init([.steps: .daily])
    ), .immediate)
  }

  @MainActor
  func testBackgroundRefreshRegistersOncePerRunAndOnChange() async throws {
    enum Event: Equatable {
      case disabled(String)
      case enabled(String, HKUpdateFrequency)
    }

    let heartRate = HKQuantityType.quantityType(forIdentifier: .heartRate)!
    let glucose = HKQuantityType.quantityType(forIdentifier: .bloodGlucose)!
    let storage = VitalHealthKitStorage(storage: .debug)
    try storage.setLocalSyncState(LocalSyncState(
      status: .active, historicalStageAnchor: Date(), defaultDaysToBackfill: 90,
      teamDataPullPreferences: nil, ingestionStart: .distantPast, ingestionEnd: nil,
      perDeviceActivityTS: false, expiresAt: .distantFuture, reportingInterval: nil,
      params: Self.params, backgroundSyncFrequencies: .init([.heartrate: .hourly])
    ))
    let initialFrequencies = [
      heartRate.identifier: HKUpdateFrequency.hourly.rawValue,
      glucose.identifier: HKUpdateFrequency.immediate.rawValue,
    ]
    storage.appliedBackgroundDeliveryFrequencies = initialFrequencies

    var events: [Event] = []
    var queriesExecuted = 0
    var store = VitalHealthKitStore.debug
    store.authorizationState = { _ in
      ([.vitals(.heartRate): true, .vitals(.glucose): true], [heartRate: .sharingAuthorized, glucose: .sharingAuthorized], [heartRate, glucose])
    }
    store.execute = { _ in queriesExecuted += 1 }
    store.disableBackgroundDelivery = { type, completion in
      events.append(.disabled(type.identifier))
      completion(true, nil)
    }
    store.enableBackgroundDelivery = { type, frequency, completion in
      events.append(.enabled(type.identifier, frequency))
      completion(true, nil)
    }

    var backend = VitalClientProtocol.debug
    backend.sdkStateSync = { _ in
      let decoder = makeClient(environment: .sandbox(.us)).configuration.decoder
      return try decoder.decode(
        UserSDKSyncStateResponse.self,
        from: Data(#"{"status":"active","background_sync_frequency":{"heartrate":"daily","glucose":"daily"}}"#.utf8)
      )
    }
    let client = VitalHealthKitClient(
      configuration: .init(value: .init(backgroundDeliveryEnabled: true, connectionPolicy: .explicit)),
      store: store, storage: storage, vitalClient: backend
    )

    try await client.checkBackgroundUpdates(isBackgroundEnabled: true)
    await waitForAppliedFrequencies(storage, initialFrequencies) { events.count >= 2 }
    XCTAssertEqual(events.count, 2)
    XCTAssertTrue(events.contains(.enabled(heartRate.identifier, .hourly)))
    XCTAssertTrue(events.contains(.enabled(glucose.identifier, .immediate)))
    let initialQueryCount = queriesExecuted
    XCTAssertGreaterThan(initialQueryCount, 0)
    events.removeAll()

    // A second refresh in the same run with nothing changed makes no HealthKit calls.
    try await client.checkBackgroundUpdates(isBackgroundEnabled: true)
    try? await Task.sleep(nanoseconds: 500_000_000)
    XCTAssertEqual(events, [])

    _ = try await client.getLocalSyncState(forceRemoteCheck: true)
    await waitForAppliedFrequencies(storage, [
      heartRate.identifier: HKUpdateFrequency.daily.rawValue,
      glucose.identifier: HKUpdateFrequency.daily.rawValue,
    ]) { events.count >= 4 }
    // Each type is disabled before it is re-enabled at its new frequency.
    for type in [heartRate, glucose] {
      let disabled = events.firstIndex(of: .disabled(type.identifier))
      let enabled = events.firstIndex(of: .enabled(type.identifier, .daily))
      XCTAssertNotNil(disabled)
      XCTAssertNotNil(enabled)
      XCTAssertLessThan(disabled ?? .max, enabled ?? .min)
    }
    XCTAssertEqual(events.count, 4)
    XCTAssertEqual(queriesExecuted, initialQueryCount)

    await client.resetAutoSync()
    XCTAssertTrue(storage.appliedBackgroundDeliveryFrequencies.isEmpty)
  }

  @MainActor
  func testBackgroundRefreshRecordsRegistrationInSyncProgress() async throws {
    SyncProgressStore.shared.clear()
    defer { SyncProgressStore.shared.clear() }

    let stepCount = HKQuantityType.quantityType(forIdentifier: .stepCount)!
    let exerciseTime = HKQuantityType.quantityType(forIdentifier: .appleExerciseTime)!
    let heartRate = HKQuantityType.quantityType(forIdentifier: .heartRate)!
    let storage = VitalHealthKitStorage(storage: .debug)
    try storage.setLocalSyncState(LocalSyncState(
      status: .active, historicalStageAnchor: Date(), defaultDaysToBackfill: 90,
      teamDataPullPreferences: nil, ingestionStart: .distantPast, ingestionEnd: nil,
      perDeviceActivityTS: false, expiresAt: .distantFuture, reportingInterval: nil,
      params: Self.params, backgroundSyncFrequencies: .init([.activity: .daily, .heartrate: .hourly])
    ))

    var store = VitalHealthKitStore.debug
    // Step count feeds both `activity` and the unconfigured `steps`, so only `activity` counts.
    // Exercise time feeds only `activity`.
    store.authorizationState = { _ in
      (
        [.activity: true, .individual(.steps): true, .vitals(.heartRate): true],
        [stepCount: .sharingAuthorized, exerciseTime: .sharingAuthorized, heartRate: .sharingAuthorized],
        [stepCount, exerciseTime, heartRate]
      )
    }

    let client = VitalHealthKitClient(
      configuration: .init(value: .init(backgroundDeliveryEnabled: true, connectionPolicy: .explicit)),
      store: store, storage: storage, vitalClient: .debug
    )
    try await client.checkBackgroundUpdates(isBackgroundEnabled: true)

    let deadline = Date().addingTimeInterval(5)
    while SyncProgressStore.shared.get().backfillTypes[.heartrate]?.backgroundDelivery == nil && Date() < deadline {
      try? await Task.sleep(nanoseconds: 10_000_000)
    }

    let progress = SyncProgressStore.shared.get().backfillTypes

    // `steps` is throttled with `activity`, since they share step count.
    XCTAssertEqual(progress[.activity]?.backgroundDelivery?.appliedFrequency, .daily)
    XCTAssertEqual(progress[.steps]?.backgroundDelivery?.appliedFrequency, .daily)
    XCTAssertEqual(progress[.heartrate]?.backgroundDelivery?.appliedFrequency, .hourly)
  }

  @MainActor
  func testRecordedBackgroundDeliveryOnlyCoversActiveResources() async throws {
    SyncProgressStore.shared.clear()
    defer { SyncProgressStore.shared.clear() }

    let stepCount = HKQuantityType.quantityType(forIdentifier: .stepCount)!
    let storage = VitalHealthKitStorage(storage: .debug)
    try storage.setLocalSyncState(LocalSyncState(
      status: .active, historicalStageAnchor: Date(), defaultDaysToBackfill: 90,
      teamDataPullPreferences: nil, ingestionStart: .distantPast, ingestionEnd: nil,
      perDeviceActivityTS: false, expiresAt: .distantFuture, reportingInterval: nil,
      params: Self.params, backgroundSyncFrequencies: .init([.activity: .daily])
    ))

    var store = VitalHealthKitStore.debug
    store.authorizationState = { _ in
      ([.activity: true], [stepCount: .sharingAuthorized], [stepCount])
    }

    let client = VitalHealthKitClient(
      configuration: .init(value: .init(backgroundDeliveryEnabled: true, connectionPolicy: .explicit)),
      store: store, storage: storage, vitalClient: .debug
    )
    try await client.checkBackgroundUpdates(isBackgroundEnabled: true)

    let deadline = Date().addingTimeInterval(5)
    while SyncProgressStore.shared.get().backfillTypes[.activity]?.backgroundDelivery == nil && Date() < deadline {
      try? await Task.sleep(nanoseconds: 10_000_000)
    }

    let progress = SyncProgressStore.shared.get().backfillTypes
    XCTAssertEqual(progress[.activity]?.backgroundDelivery?.appliedFrequency, .daily)
    XCTAssertNil(progress[.steps]?.backgroundDelivery)
  }

  @MainActor
  func testFailedRegistrationKeepsTheEarlierAppliedFrequency() async throws {
    SyncProgressStore.shared.clear()
    defer { SyncProgressStore.shared.clear() }

    let heartRate = HKQuantityType.quantityType(forIdentifier: .heartRate)!
    let glucose = HKQuantityType.quantityType(forIdentifier: .bloodGlucose)!
    let storage = VitalHealthKitStorage(storage: .debug)
    try storage.setLocalSyncState(LocalSyncState(
      status: .active, historicalStageAnchor: Date(), defaultDaysToBackfill: 90,
      teamDataPullPreferences: nil, ingestionStart: .distantPast, ingestionEnd: nil,
      perDeviceActivityTS: false, expiresAt: .distantFuture, reportingInterval: nil,
      params: Self.params, backgroundSyncFrequencies: .init([.heartrate: .hourly])
    ))
    // Registered at hourly in an earlier run. Registering it again in this run fails.
    storage.appliedBackgroundDeliveryFrequencies = [heartRate.identifier: HKUpdateFrequency.hourly.rawValue]

    var store = VitalHealthKitStore.debug
    store.authorizationState = { _ in
      (
        [.vitals(.heartRate): true, .vitals(.glucose): true],
        [heartRate: .sharingAuthorized, glucose: .sharingAuthorized],
        [heartRate, glucose]
      )
    }
    store.enableBackgroundDelivery = { type, _, completion in
      completion(type != heartRate, nil)
    }

    let client = VitalHealthKitClient(
      configuration: .init(value: .init(backgroundDeliveryEnabled: true, connectionPolicy: .explicit)),
      store: store, storage: storage, vitalClient: .debug
    )
    try await client.checkBackgroundUpdates(isBackgroundEnabled: true)

    let deadline = Date().addingTimeInterval(5)
    while SyncProgressStore.shared.get().backfillTypes[.glucose]?.backgroundDelivery == nil && Date() < deadline {
      try? await Task.sleep(nanoseconds: 10_000_000)
    }

    let progress = SyncProgressStore.shared.get().backfillTypes
    XCTAssertEqual(progress[.glucose]?.backgroundDelivery?.appliedFrequency, .immediate)
    // The registration from the earlier run is still in place.
    XCTAssertEqual(progress[.heartrate]?.backgroundDelivery?.appliedFrequency, .hourly)
    XCTAssertEqual(client.backgroundDeliveryEnablement.failures, [heartRate])
  }

  func testRecordingBackgroundDeliveryKeepsUnchangedRegistrationsAndClearsRemovedOnes() {
    let store = SyncProgressStore()
    let earlier = Date(timeIntervalSince1970: 0)
    let later = Date(timeIntervalSince1970: 3600)

    func delivery(_ frequency: SyncProgress.BackgroundDeliveryFrequency, at date: Date) -> SyncProgress.BackgroundDelivery {
      SyncProgress.BackgroundDelivery(appliedFrequency: frequency, updatedAt: date)
    }

    store.recordBackgroundDelivery([.heartrate: delivery(.hourly, at: earlier), .glucose: delivery(.daily, at: earlier)])

    // Heart rate is unchanged, so it keeps its timestamp. Glucose is no longer registered.
    store.recordBackgroundDelivery([.heartrate: delivery(.hourly, at: later)])
    XCTAssertEqual(store.get().backfillTypes[.heartrate]?.backgroundDelivery?.updatedAt, earlier)
    XCTAssertNil(store.get().backfillTypes[.glucose]?.backgroundDelivery)

    store.recordBackgroundDelivery([.heartrate: delivery(.daily, at: later)])
    XCTAssertEqual(store.get().backfillTypes[.heartrate]?.backgroundDelivery?.updatedAt, later)
  }

  func testBackgroundDeliveryInSyncProgressEncodesForTheBackend() throws {
    var progress = SyncProgress()
    progress.backfillTypes[.activity] = SyncProgress.Resource(
      backgroundDelivery: SyncProgress.BackgroundDelivery(
        appliedFrequency: .hourly,
        updatedAt: Date(timeIntervalSince1970: 0)
      )
    )

    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    encoder.dateEncodingStrategy = .iso8601
    let json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(progress)) as? [String: Any])
    let resources = try XCTUnwrap(json["backfill_types"] as? [String: Any])
    let activity = try XCTUnwrap(resources["activity"] as? [String: Any])
    let delivery = try XCTUnwrap(activity["background_delivery"] as? [String: Any])

    XCTAssertEqual(delivery["applied_frequency"] as? String, "hourly")
    XCTAssertEqual(delivery["updated_at"] as? String, "1970-01-01T00:00:00Z")
    XCTAssertEqual(delivery.count, 2)
  }

  @MainActor
  private func waitForAppliedFrequencies(
    _ storage: VitalHealthKitStorage,
    _ expected: [String: HKUpdateFrequency.RawValue],
    registrationObserved: () -> Bool
  ) async {
    let deadline = Date().addingTimeInterval(5)
    while (!registrationObserved() || storage.appliedBackgroundDeliveryFrequencies != expected) && Date() < deadline {
      try? await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertEqual(storage.appliedBackgroundDeliveryFrequencies, expected)
  }
}
