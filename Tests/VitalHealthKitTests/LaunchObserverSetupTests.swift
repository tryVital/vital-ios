import XCTest
import HealthKit

@_spi(VitalSDKInternals) @testable import VitalCore
@testable import VitalHealthKit

/// HealthKit requires the observer queries to be set up before
/// `application(_:didFinishLaunchingWithOptions:)` returns.
final class LaunchObserverSetupTests: XCTestCase {
  private var gistDirectory: URL!
  private let stepCount = HKQuantityType.quantityType(forIdentifier: .stepCount)!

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
  func testAuthorizationCheckRecordsTypesForNextLaunch() async {
    let observedTypes = ObservedSampleTypesStore(gistStorage: VitalGistStorage(directoryURL: gistDirectory))
    let recorder = StoreRecorder()
    let client = makeClient(observedTypes: observedTypes, recorder: recorder, determined: [stepCount])

    client.setConfiguration(configuration: .init(backgroundDeliveryEnabled: true))
    XCTAssertEqual(recorder.queryCount, 0, "Nothing is known before the first authorization check")

    await waitUntil { observedTypes.get() != nil }
    XCTAssertEqual(observedTypes.get(), [stepCount.identifier])
    XCTAssertEqual(recorder.queryCount, 1)
    XCTAssertEqual(recorder.enabledTypes, [stepCount.identifier])
  }

  @MainActor
  func testUnchangedAuthorizationKeepsObserversFromLaunch() async {
    let observedTypes = ObservedSampleTypesStore(gistStorage: VitalGistStorage(directoryURL: gistDirectory))
    observedTypes.set([stepCount.identifier])
    let recorder = StoreRecorder()
    let client = makeClient(observedTypes: observedTypes, recorder: recorder, determined: [stepCount])

    client.setConfiguration(configuration: .init(backgroundDeliveryEnabled: true))
    let queriesAtLaunch = recorder.queryCount

    // Let the authorization check run.
    try? await Task.sleep(nanoseconds: 200_000_000)

    XCTAssertEqual(recorder.queryCount, queriesAtLaunch)
    XCTAssertEqual(recorder.stoppedCount, 0)
  }

  private func makeClient(
    observedTypes: ObservedSampleTypesStore,
    recorder: StoreRecorder,
    determined: Set<HKObjectType> = []
  ) -> VitalHealthKitClient {
    var store = VitalHealthKitStore.debug
    store.authorizationState = { _ in ([:], [:], determined) }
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

  var queryCount: Int { lock.withLock { queries.count } }
  var stoppedCount: Int { lock.withLock { stops } }
  var enabledTypes: Set<String> { lock.withLock { enabled } }

  func recordQuery(_ query: HKObserverQuery) { lock.withLock { queries.append(query) } }
  func recordStop() { lock.withLock { stops += 1 } }
  func recordEnabled(_ type: HKObjectType) { lock.withLock { _ = enabled.insert(type.identifier) } }
}
