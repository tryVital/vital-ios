import XCTest
import HealthKit

@_spi(VitalSDKInternals) @testable import VitalCore
@testable import VitalHealthKit

/// HealthKit requires the observer queries to be set up before
/// `application(_:didFinishLaunchingWithOptions:)` returns.
final class LaunchObserverSetupTests: XCTestCase {
  private var gistDirectory: URL!
  private let stepCount = HKQuantityType.quantityType(forIdentifier: .stepCount)!
  private let heartRate = HKQuantityType.quantityType(forIdentifier: .heartRate)!

  override func setUp() {
    gistDirectory = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
  }

  override func tearDown() {
    try? FileManager.default.removeItem(at: gistDirectory)
  }

  @MainActor
  func testObserversFromLastLaunchAreSetUpBeforeConfigurationReturns() {
    let observedTypes = ObservedSampleTypesStore(gistStorage: VitalGistStorage(directoryURL: gistDirectory))
    observedTypes.set([stepCount.identifier])
    let recorder = StoreRecorder()
    let client = makeClient(observedTypes: observedTypes, recorder: recorder)

    client.setConfiguration(configuration: .init(backgroundDeliveryEnabled: true))

    // No await in between: set up synchronously.
    XCTAssertEqual(recorder.queryCount, 1)
    XCTAssertEqual(recorder.enabledTypes, [stepCount.identifier])
  }

  @MainActor
  func testObserversFromLastLaunchKeepTheirAppliedFrequency() {
    let observedTypes = ObservedSampleTypesStore(gistStorage: VitalGistStorage(directoryURL: gistDirectory))
    observedTypes.set([stepCount.identifier])
    let storage = VitalHealthKitStorage(storage: .debug)
    storage.appliedBackgroundDeliveryFrequencies = [stepCount.identifier: HKUpdateFrequency.hourly.rawValue]
    var frequencies: [HKUpdateFrequency] = []
    var store = VitalHealthKitStore.debug
    store.execute = { _ in }
    store.enableBackgroundDelivery = { _, frequency, completion in
      frequencies.append(frequency)
      completion(true, nil)
    }
    let client = VitalHealthKitClient(
      configuration: .init(),
      store: store,
      storage: storage,
      configurationStore: HealthConfigurationStore(gistStorage: VitalGistStorage(directoryURL: gistDirectory)),
      observedSampleTypesStore: observedTypes
    )

    client.setConfiguration(configuration: .init(backgroundDeliveryEnabled: true))

    XCTAssertEqual(frequencies, [.hourly])
  }

  @MainActor
  func testAuthorizationCheckRecordsTypesForNextLaunch() async {
    let observedTypes = ObservedSampleTypesStore(gistStorage: VitalGistStorage(directoryURL: gistDirectory))
    let recorder = StoreRecorder()
    let client = makeClient(observedTypes: observedTypes, recorder: recorder, granted: [stepCount])

    client.setConfiguration(configuration: .init(backgroundDeliveryEnabled: true))
    XCTAssertEqual(recorder.queryCount, 0, "Nothing is known before the first authorization check")

    await waitUntil { observedTypes.get() != nil }
    XCTAssertEqual(observedTypes.get(), [stepCount.identifier])
    XCTAssertEqual(recorder.queryCount, 1)
    XCTAssertEqual(recorder.enabledTypes, [stepCount.identifier])
  }

  @MainActor
  func testUnchangedAuthorizationKeepsObserversFromLaunch() async throws {
    let observedTypes = ObservedSampleTypesStore(gistStorage: VitalGistStorage(directoryURL: gistDirectory))
    observedTypes.set([stepCount.identifier])
    let recorder = StoreRecorder()
    let client = makeClient(observedTypes: observedTypes, recorder: recorder, granted: [stepCount])

    client.setConfiguration(configuration: .init(backgroundDeliveryEnabled: true))
    XCTAssertEqual(recorder.queryCount, 1)

    // Checks are serialized, so this one completes after the one spawned by the configuration.
    try await client.checkBackgroundUpdates(isBackgroundEnabled: true)

    XCTAssertGreaterThan(recorder.authorizationChecks, 0)
    XCTAssertEqual(recorder.queryCount, 1)
    XCTAssertEqual(recorder.stoppedCount, 0)
  }

  @MainActor
  func testChangedAuthorizationReplacesObserversFromLaunch() async throws {
    let observedTypes = ObservedSampleTypesStore(gistStorage: VitalGistStorage(directoryURL: gistDirectory))
    observedTypes.set([stepCount.identifier])
    let recorder = StoreRecorder()
    let client = makeClient(observedTypes: observedTypes, recorder: recorder, granted: [heartRate])

    client.setConfiguration(configuration: .init(backgroundDeliveryEnabled: true))
    try await client.checkBackgroundUpdates(isBackgroundEnabled: true)

    XCTAssertEqual(recorder.queryCount, 2)
    XCTAssertEqual(recorder.stoppedCount, 1)
    XCTAssertEqual(observedTypes.get(), [heartRate.identifier])
  }

  @MainActor
  func testObserversFromLaunchAreKeptUntilFirstUnlock() async throws {
    let observedTypes = ObservedSampleTypesStore(gistStorage: VitalGistStorage(directoryURL: gistDirectory))
    observedTypes.set([stepCount.identifier])
    let recorder = StoreRecorder()
    // HealthKit may report nothing as determined before first unlock.
    let client = makeClient(observedTypes: observedTypes, recorder: recorder, granted: [])
    client.protectedData = ProtectedDataTracker(notificationCenter: NotificationCenter(), probe: { false })

    client.setConfiguration(configuration: .init(backgroundDeliveryEnabled: true))
    try await client.checkBackgroundUpdates(isBackgroundEnabled: true)

    XCTAssertEqual(recorder.queryCount, 1)
    XCTAssertEqual(recorder.stoppedCount, 0)
    XCTAssertEqual(observedTypes.get(), [stepCount.identifier])
  }

  @MainActor
  func testAllAskedTypesOfAResourceAreObserved() async throws {
    let observedTypes = ObservedSampleTypesStore(gistStorage: VitalGistStorage(directoryURL: gistDirectory))
    let recorder = StoreRecorder()
    // Meal has only optional types. Every asked one must be observed, not just the first found.
    let dietary: [HKQuantityType] = [.init(.dietaryProtein), .init(.dietarySugar), .init(.dietaryFiber)]
    let client = makeClient(observedTypes: observedTypes, recorder: recorder, granted: Set(dietary))

    client.setConfiguration(configuration: .init(backgroundDeliveryEnabled: true))
    try await client.checkBackgroundUpdates(isBackgroundEnabled: true)

    XCTAssertEqual(observedTypes.get(), Set(dietary.map(\.identifier)))
  }

  private func makeClient(
    observedTypes: ObservedSampleTypesStore,
    recorder: StoreRecorder,
    granted: Set<HKObjectType> = []
  ) -> VitalHealthKitClient {
    var store = VitalHealthKitStore.debug
    store.authorizationState = { _ in
      recorder.recordAuthorizationCheck()
      let statuses = Dictionary(uniqueKeysWithValues: granted.map { ($0, HKAuthorizationStatus.sharingAuthorized) })
      return ([:], statuses, granted)
    }
    store.execute = { query in recorder.recordQuery(query) }
    store.stop = { _ in recorder.recordStop() }
    store.enableBackgroundDelivery = { type, _, completion in
      recorder.recordEnabled(type)
      completion(true, nil)
    }

    return VitalHealthKitClient(
      configuration: .init(),
      store: store,
      storage: .init(storage: .debug),
      configurationStore: HealthConfigurationStore(gistStorage: VitalGistStorage(directoryURL: gistDirectory)),
      observedSampleTypesStore: observedTypes
    )
  }

  private func waitUntil(_ condition: () -> Bool) async {
    let deadline = Date().addingTimeInterval(30)
    while !condition() && Date() < deadline {
      try? await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertTrue(condition())
  }
}

private final class StoreRecorder: @unchecked Sendable {
  private let lock = NSLock()
  private var queries: [HKObserverQuery] = []
  private var enabled: Set<String> = []
  private var stops = 0
  private var checks = 0

  var queryCount: Int { lock.withLock { queries.count } }
  var stoppedCount: Int { lock.withLock { stops } }
  var authorizationChecks: Int { lock.withLock { checks } }
  var enabledTypes: Set<String> { lock.withLock { enabled } }

  func recordQuery(_ query: HKObserverQuery) { lock.withLock { queries.append(query) } }
  func recordStop() { lock.withLock { stops += 1 } }
  func recordAuthorizationCheck() { lock.withLock { checks += 1 } }
  func recordEnabled(_ type: HKObjectType) { lock.withLock { _ = enabled.insert(type.identifier) } }
}
