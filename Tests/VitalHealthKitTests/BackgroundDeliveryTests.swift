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

  func testSharedSampleTypeWaitsForBothHistoricalStages() {
    let storage = VitalHealthKitStorage(storage: .debug)
    let client = VitalHealthKitClient(store: .debug, storage: storage, vitalClient: .debug)
    let type = HKQuantityType.quantityType(forIdentifier: .basalBodyTemperature)!
    let temperature = VitalHealthKitStore.remapResource(.basalBodyTemperature)
    let cycle = VitalHealthKitStore.remapResource(.menstrualCycle)
    let configured = BackgroundSyncFrequencies([.basalBodyTemperature: .daily, .menstrualCycle: .daily])
    storage.markHistoricalStageDone(for: temperature)

    XCTAssertEqual(client.desiredBackgroundDeliveryFrequency(
      for: type, activeResources: [temperature, cycle], configuredFrequencies: configured
    ), .immediate)

    storage.markHistoricalStageDone(for: cycle)
    XCTAssertEqual(client.desiredBackgroundDeliveryFrequency(
      for: type, activeResources: [temperature, cycle], configuredFrequencies: configured
    ), .daily)
  }

  func testSharedSampleTypeUsesMostFrequentResource() {
    let storage = VitalHealthKitStorage(storage: .debug)
    let client = VitalHealthKitClient(store: .debug, storage: storage, vitalClient: .debug)
    let type = HKQuantityType.quantityType(forIdentifier: .basalBodyTemperature)!
    let temperature = VitalHealthKitStore.remapResource(.basalBodyTemperature)
    let cycle = VitalHealthKitStore.remapResource(.menstrualCycle)
    storage.markHistoricalStageDone(for: temperature)
    storage.markHistoricalStageDone(for: cycle)

    // An unconfigured resource is not throttled, so the shared type stays immediate.
    XCTAssertEqual(client.desiredBackgroundDeliveryFrequency(
      for: type, activeResources: [temperature, cycle],
      configuredFrequencies: .init([.basalBodyTemperature: .daily])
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

  func testDesiredFrequencyDependsOnHistoricalStageAndResourceEntry() {
    let storage = VitalHealthKitStorage(storage: .debug)
    let client = VitalHealthKitClient(store: .debug, storage: storage, vitalClient: .debug)
    let type = HKQuantityType.quantityType(forIdentifier: .heartRate)!
    let resource = VitalHealthKitStore.remapResource(.vitals(.heartRate))
    let configured = BackgroundSyncFrequencies([.heartrate: .daily])

    XCTAssertEqual(client.desiredBackgroundDeliveryFrequency(
      for: type, activeResources: [resource], configuredFrequencies: configured
    ), .immediate)

    storage.markHistoricalStageDone(for: resource)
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
    let heartRateResource = VitalHealthKitStore.remapResource(.vitals(.heartRate))
    let glucoseResource = VitalHealthKitStore.remapResource(.vitals(.glucose))
    let storage = VitalHealthKitStorage(storage: .debug)
    storage.markHistoricalStageDone(for: heartRateResource)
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
      glucose.identifier: HKUpdateFrequency.immediate.rawValue,
    ]) { events.count >= 2 }
    XCTAssertEqual(events, [
      .disabled(heartRate.identifier), .enabled(heartRate.identifier, .daily),
    ])
    XCTAssertEqual(queriesExecuted, initialQueryCount)
    events.removeAll()

    client.markHistoricalStageDone(for: glucoseResource)
    await waitForAppliedFrequencies(storage, [
      heartRate.identifier: HKUpdateFrequency.daily.rawValue,
      glucose.identifier: HKUpdateFrequency.daily.rawValue,
    ]) { events.count >= 2 }
    XCTAssertEqual(events, [
      .disabled(glucose.identifier), .enabled(glucose.identifier, .daily),
    ])
    XCTAssertEqual(queriesExecuted, initialQueryCount)

    await client.resetAutoSync()
    XCTAssertTrue(storage.appliedBackgroundDeliveryFrequencies.isEmpty)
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
