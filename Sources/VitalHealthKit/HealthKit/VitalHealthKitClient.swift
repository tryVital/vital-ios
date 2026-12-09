import HealthKit
import Combine
import os.log
import UIKit
@_spi(VitalSDKInternals) import VitalCore
import BackgroundTasks

let processingTaskIdentifier = "io.tryvital.VitalHealthKit.ProcessingTask"
let backgroundSyncBudget: TimeInterval = 20

func backgroundSyncDeadline(
  from currentTime: DispatchTime = .now()
) -> DispatchTime {
  currentTime + backgroundSyncBudget
}

func backgroundSyncDuration(
  deadline: DispatchTime,
  currentTime: DispatchTime
) -> TimeInterval? {
  guard deadline.uptimeNanoseconds > currentTime.uptimeNanoseconds else {
    return nil
  }

  let remaining = TimeInterval(deadline.uptimeNanoseconds - currentTime.uptimeNanoseconds)
    / TimeInterval(NSEC_PER_SEC)
  return remaining
}

public enum PermissionStatus: Equatable, Sendable {
  case asked
  case notAsked
}

public enum PermissionOutcome: Equatable, Sendable {
  case success
  case failure(String)
  case healthKitNotAvailable
}

@objc public class VitalHealthKitClient: NSObject {
  public enum ConnectionStatus {
    /// The Health SDK is using `ConnectionPolicy.autoConnect`.
    case autoConnect

    /// There is an active HealthKit connection.
    /// The Health SDK is using `ConnectionPolicy.explicit`.
    case connected

    /// There is an active HealthKit connection, but it is paused due to user ingestion bounds set via the Junction API.
    /// The Health SDK is using `ConnectionPolicy.explicit`.
    case connectionPaused

    /// There is no active HealthKit connection.
    /// The Health SDK is using `ConnectionPolicy.explicit`.
    case disconnected
  }

  public enum Status {
    case failedSyncing(VitalResource, Error?)
    case successSyncing(VitalResource, ProcessedResourceData)
    case nothingToSync(VitalResource)
    case syncing(VitalResource)
    case syncingCompleted
  }

  public static var shared: VitalHealthKitClient {
    clientInitLock.withLock {
      guard let value = client else {
        let newClient = VitalHealthKitClient()
        Self.client = newClient
        Self.bind(newClient, core: VitalClient.shared)
        return newClient
      }

      return value
    }
  }

  private static let clientInitLock = NSLock()
  private static var client: VitalHealthKitClient?

  let storage: VitalHealthKitStorage
  let workoutStreamWorklist: WorkoutStreamWorklistStore

  let store: VitalHealthKitStore
  let configurationStore: HealthConfigurationStore
  let observedSampleTypesStore: ObservedSampleTypesStore
  let vitalClient: VitalClientProtocol

  let _status: PassthroughSubject<Status, Never>
  private var backgroundDeliveryTask: BackgroundDeliveryTask? = nil
  /// Sample types registered for background delivery in this process run. Each type is
  /// re-registered once per run, since registrations may not survive a relaunch.
  @MainActor private var backgroundDeliveryRegisteredThisRun: Set<String> = []
  let backgroundDeliveryEnablement = BackgroundDeliveryEnablement()

  private var cancellables: Set<AnyCancellable> = []

  internal let backgroundDeliveryEnabled: ProtectedBox<Bool> = .init(value: false)

  /// Sync state is stored in UserDefaults, which reads empty before first unlock.
  var protectedData = ProtectedDataTracker.shared
  var isCoreSignedIn: () -> Bool = { VitalClient.status.contains(.signedIn) }
  let resourcesDeferredUntilUnlock = DeferredResources()
  private let backendSyncStateParkingLot = ParkingLot()
  private let connectDisconnectParkingLot = ParkingLot()
  private let backgroundDeliveryRegistration = ParkingLot().semaphore

  /// `checkBackgroundUpdates` suspends between reading and replacing the observer task.
  /// Overlapping calls would each register a set of observers.
  private let backgroundUpdatesParkingLot = ParkingLot()

  let configuration: ProtectedBox<Configuration>

  private(set) lazy var history = HistoricalBackfillCoordinator(client: self)
  let syncSerializerLock = NSLock()
  var syncSerializer: [SyncSerializerKey: ParkingLot] = [:]

  var scope = SupervisorScope()

  private var isAutoSyncConfigured: Bool {
    backgroundDeliveryEnabled.value ?? false
  }

  private let _connectionStatusDidChange = PassthroughSubject<Void, Never>()

  @available(*, deprecated, message:"Use `VitalHealthKitClient.shared.syncProgressPublisher`.")
  public var status: AnyPublisher<Status, Never> {
    return _status.eraseToAnyPublisher()
  }

  init(
    configuration: ProtectedBox<Configuration> = .init(),
    store: VitalHealthKitStore = .live,
    storage: VitalHealthKitStorage = .init(storage: .live),
    configurationStore: HealthConfigurationStore = .init(),
    observedSampleTypesStore: ObservedSampleTypesStore = .init(),
    vitalClient: VitalClientProtocol = .live,
    workoutStreamWorklist: WorkoutStreamWorklistStore = .shared
  ) {
    self.store = store
    self.storage = storage
    self.workoutStreamWorklist = workoutStreamWorklist
    self.configurationStore = configurationStore
    self.observedSampleTypesStore = observedSampleTypesStore
    self.vitalClient = vitalClient
    self.configuration = configuration

    self._status = PassthroughSubject<Status, Never>()

    super.init()

    // Initialize the coordinator before sync can be called from concurrent tasks.
    _ = history
  }

  private static func bind(_ client: VitalHealthKitClient, core: VitalClient) {
    let signOutCatchUp = SignOutCatchUp(storage: client.storage, configurationStore: client.configurationStore)

    // Clean up for any sign-out that happened before this point, before sync can start.
    signOutCatchUp.catchUp(coreEpoch: VitalClient.signOutEpoch)

    core.registerSignoutTask {
      // NOTE: The connection should not be automatically disconnected upon signout.
      // If we are supporting this behaviour, it must be an opt-in.

      await client.resetAutoSync()
      client.clearStoredConfiguration()

      // The Core SDK records the new epoch before running sign-out tasks.
      signOutCatchUp.markCleanedUp(coreEpoch: VitalClient.signOutEpoch)

    } completion: {
      client._connectionStatusDidChange.send(())
    }

    client.registerProcessingTaskHandlers()

    client.retryBackgroundDeliveryEnablementOnUnlock()
    client.resumeSyncOnUnlock()

    AppStateTracker.shared.register { state in
      Task { @MainActor in
        client.history.appStateDidChange()
      }

      switch state.status {
      case .background, .launching:
        break

      case .foreground:
        client.retryFailedBackgroundDeliveryEnablement()
        client.scheduleDeprioritizedResourceRetries()

        // Sync profile since most of the content is not observable.
        Task(priority: .high) {
          if try await client.store.authorizationState([.profile]).isActive[.profile]! {
            await client.withUIKitBackgroundTask("vital-sync-profile") {
              await client.sync(RemappedVitalResource(wrapped: .profile), [.maintenanceTask])
            }
          }
        }

      case .terminating:
        Task(priority: .high) {
          await client.scope.cancel()
          SyncProgressStore.shared.flush()
        }
      }
    }
  }

  /// Only use this method if you are working from Objc.
  /// Please use the async/await configure method when working from Swift.
  @objc public static func configure(
    backgroundDeliveryEnabled: Bool = false,
    numberOfDaysToBackFill: Int = 90,
    logsEnabled: Bool = true
  ) {
    configure(
      .init(
        backgroundDeliveryEnabled: backgroundDeliveryEnabled,
        numberOfDaysToBackFill: numberOfDaysToBackFill,
        logsEnabled: logsEnabled
      )
    )
  }

  // IMPORTANT: The synchronous `configure(3)` is the preferred version over this async one.
  //
  // The async overload is still kept here for source compatibility, because Swift always ignores
  // the non-async overload sharing the same method signature, even if the async version is
  // deprecated.
  @_disfavoredOverload
  public static func configure(
    _ configuration: Configuration = .init()
  ) async {
    self.shared.setConfiguration(configuration: configuration)
  }

  public static func configure(
    _ configuration: Configuration = .init()
  ) {
    self.shared.setConfiguration(configuration: configuration)
  }

  @objc(automaticConfigurationWithCompletion:)
  public static func automaticConfiguration(completion: (() -> Void)? = nil) {
    do {
      // The configuration is readable before first unlock, so the observer queries are set up
      // during app launch, as HealthKit requires.
      guard let payload = try self.shared.configurationStore.get() else {
        completion?()
        return
      }

      configure(payload)
      VitalClient.automaticConfiguration(completion: completion)
    } catch let error {
      completion?()
      /// Bailout, there's nothing else to do here.
      /// (But still try to log it if we have a logger around)
      VitalLogger.healthKit.error("Failed to perform automatic configuration: \(error)")
    }
  }

  /// **Synchronously** set the configuration and kick off the side effects.
  ///
  /// - important: This cannot not be `async` due to background observer registration
  /// timing requirement by HealthKit. Instead, spawn async tasks if necessary,
  func setConfiguration(
    configuration: Configuration
  ) {
    do {
      try configurationStore.set(configuration)
    }
    catch {
      VitalLogger.healthKit.info("We weren't able to store Configuration: \(error)")
    }

    self.configuration.set(value: configuration)
    _connectionStatusDidChange.send(())

    scope.task(priority: .high) {
      // Try to revalidate the LocalSyncState if a revalidation is due.
      // Gracefully ignore the exception thrown by getLocalSyncState().
      _ = try await self.getLocalSyncState()
    }

    if configuration.backgroundDeliveryEnabled && backgroundDeliveryEnabled.value != true {
      backgroundDeliveryEnabled.set(value: true)

      // Before returning: HealthKit requires the observer queries to be set up before app launch
      // completes. `checkBackgroundUpdates` below reconciles them with the current authorization.
      observeSampleTypesObservedLastTime()

      scope.task(priority: .high) {
        let enabled = await self.backgroundDeliveryEnabled.get()
        try await self.checkBackgroundUpdates(isBackgroundEnabled: enabled)
        self.scheduleUnnotifiedResourceRescue()
      }
    }
  }
}

public extension VitalHealthKitClient {
  enum ConnectionPolicy: String, Codable, Sendable {
    case autoConnect
    case explicit
  }

  struct Configuration: Codable {
    /// Deprecated: the SDK always runs in automatic mode.
    public enum DataPushMode: String, Codable {
      case manual
      case automatic
    }

    public let backgroundDeliveryEnabled: Bool
    public let numberOfDaysToBackFill: Int
    public let logsEnabled: Bool
    public let sleepDataAllowlist: AppAllowlist
    public let connectionPolicy: ConnectionPolicy

    @available(*, deprecated, message: "The SDK always runs in automatic mode.")
    public var mode: DataPushMode {
      .automatic
    }

    public init(
      backgroundDeliveryEnabled: Bool = false,
      numberOfDaysToBackFill: Int = 90,
      logsEnabled: Bool = true,
      sleepDataAllowlist: AppAllowlist = .specific(AppIdentifier.defaultsleepDataAllowlist),
      connectionPolicy: ConnectionPolicy = .autoConnect
    ) {
      self.backgroundDeliveryEnabled = backgroundDeliveryEnabled
      self.numberOfDaysToBackFill = min(numberOfDaysToBackFill, 1095)
      self.logsEnabled = logsEnabled
      self.sleepDataAllowlist = sleepDataAllowlist
      self.connectionPolicy = connectionPolicy
    }

    @available(*, deprecated, message: "The SDK always runs in automatic mode. `mode` is ignored.")
    public init(
      backgroundDeliveryEnabled: Bool = false,
      numberOfDaysToBackFill: Int = 90,
      logsEnabled: Bool = true,
      mode: DataPushMode,
      sleepDataAllowlist: AppAllowlist = .specific(AppIdentifier.defaultsleepDataAllowlist),
      connectionPolicy: ConnectionPolicy = .autoConnect
    ) {
      self.init(
        backgroundDeliveryEnabled: backgroundDeliveryEnabled,
        numberOfDaysToBackFill: numberOfDaysToBackFill,
        logsEnabled: logsEnabled,
        sleepDataAllowlist: sleepDataAllowlist,
        connectionPolicy: connectionPolicy
      )
    }

    enum CodingKeys: String, CodingKey {
      case backgroundDeliveryEnabled
      case numberOfDaysToBackFill
      case logsEnabled
      case mode
      case sleepDataAllowlist
      case connectionPolicy
    }

    /// A stored `mode` is ignored: configurations saved in manual mode run in automatic mode.
    public init(from decoder: any Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      self.backgroundDeliveryEnabled = try container.decode(Bool.self, forKey: .backgroundDeliveryEnabled)
      self.numberOfDaysToBackFill = try container.decode(Int.self, forKey: .numberOfDaysToBackFill)
      self.logsEnabled = try container.decode(Bool.self, forKey: .logsEnabled)
      self.sleepDataAllowlist = try container.decodeIfPresent(AppAllowlist.self, forKey: .sleepDataAllowlist)
      ?? .specific(AppIdentifier.defaultsleepDataAllowlist)
      self.connectionPolicy = try container.decodeIfPresent(ConnectionPolicy.self, forKey: .connectionPolicy) ?? .autoConnect
    }

    public func encode(to encoder: any Encoder) throws {
      var container = encoder.container(keyedBy: CodingKeys.self)
      try container.encode(backgroundDeliveryEnabled, forKey: .backgroundDeliveryEnabled)
      try container.encode(numberOfDaysToBackFill, forKey: .numberOfDaysToBackFill)
      try container.encode(logsEnabled, forKey: .logsEnabled)
      // Older SDKs require `mode` to decode the configuration.
      try container.encode(DataPushMode.automatic, forKey: .mode)
      try container.encode(sleepDataAllowlist, forKey: .sleepDataAllowlist)
      try container.encode(connectionPolicy, forKey: .connectionPolicy)
    }
  }

  private struct BackgroundDeliveryTask {
    let task: TaskHandle?
    /// Identifiers of the observed sample types.
    let observedTypes: Set<String>
    let sampleTypes: Set<HKSampleType>
    /// Resources active at the last authorization check, which decide registration frequencies.
    /// Unknown for observers set up at launch, until the check.
    var activeResources: Set<RemappedVitalResource>?
    let streamContinuation: AsyncStream<BackgroundDeliveryStage>.Continuation

    func cancel() {
      streamContinuation.finish()
      task?.cancel()
    }
  }
}

extension VitalHealthKitClient {

  @MainActor
  func checkBackgroundUpdates(isBackgroundEnabled: Bool) async throws {
    guard isBackgroundEnabled else { return }

    try await backgroundUpdatesParkingLot.semaphore.acquire()
    defer { backgroundUpdatesParkingLot.semaphore.release() }

    // Submitted on every check, so that a broken chain of processing tasks is repaired.
    defer {
      scope.task(priority: .utility) {
        await self.submitProcessingTasksIfNeeded()
      }
    }

    // HealthKit may report authorization as undetermined before first unlock. Keep the observers
    // set up at launch until it is available: resuming after unlock checks again.
    guard backgroundDeliveryTask == nil || protectedData.isAvailable else {
      VitalLogger.healthKit.info("keeping observers from launch until first unlock", source: "BgDelivery")
      return
    }

    let state = try await authorizationState(store: self.store)

    // Every type asked for. Not `determinedObjectTypes`, which stops at the first determined
    // optional type of a resource, and so varies between launches.
    let bundles = observedSampleTypeBundles { state.askedPermissions.contains($0) }
    let observedTypes = Set(bundles.flatMap { $0.map(\.identifier) })

    // Reconfigure the observers only if the set of observed types has changed, or we have not
    // configured them before.
    if observedTypes != backgroundDeliveryTask?.observedTypes {
      startObservers(for: bundles)
      observedSampleTypesStore.set(observedTypes)
    }

    // Registration frequencies may have changed even when the observed types have not.
    backgroundDeliveryTask?.activeResources = state.activeResources
    scheduleBackgroundDeliveryRefresh()
  }

  /// Observes the sample types observed at the last authorization check, if any.
  ///
  /// Called synchronously during app launch, since HealthKit requires the observer queries to be
  /// set up before `application(_:didFinishLaunchingWithOptions:)` returns.
  private func observeSampleTypesObservedLastTime() {
    guard let observedTypes = observedSampleTypesStore.get() else {
      // First launch with background delivery: `checkBackgroundUpdates` sets them up.
      VitalLogger.healthKit.info("no observed types from last launch", source: "BgDelivery")
      return
    }

    guard Thread.isMainThread else {
      // Not during app launch, which runs on the main thread. Starting the observers
      // asynchronously could replace the ones set up by `checkBackgroundUpdates`.
      VitalLogger.healthKit.info("not on main thread; deferring to authorization check", source: "BgDelivery")
      return
    }

    MainActor.assumeIsolated {
      guard backgroundDeliveryTask == nil else {
        return
      }

      let bundles = observedSampleTypeBundles { observedTypes.contains($0.identifier) }
      startObservers(for: bundles)
      // The authorization check that follows registers each type at its configured frequency.
      enableBackgroundDeliveryAtAppliedFrequency(for: bundles.lazy.flatMap { $0 })
    }
  }

  /// The observed sample types, grouped into the bundles observed by one query, keeping only
  /// the types in `isIncluded`.
  private func observedSampleTypeBundles(
    _ isIncluded: (HKSampleType) -> Bool
  ) -> Set<[HKSampleType]> {
    Set(
      observedSampleTypes()
        .map { $0.filter(isIncluded) }
        .filter { !$0.isEmpty }
    )
  }

  /// Replaces the observers, and enables background delivery for their sample types.
  ///
  /// Synchronous, so that it can run during app launch.
  @MainActor
  private func startObservers(for bundles: Set<[HKSampleType]>) {
    // Read at the time of replacement, not before an await, so the replaced observers are stopped.
    backgroundDeliveryTask?.cancel()

    let typesCount = bundles.reduce(0) { $0 + $1.count }
    VitalLogger.healthKit.info("will observe \(typesCount) types", source: "StartObservers")

    // Failures of sample types no longer observed no longer apply.
    backgroundDeliveryEnablement.retain(only: Set(bundles.lazy.flatMap { $0 }))

    let stream: AsyncStream<BackgroundDeliveryStage>
    let streamContinuation: AsyncStream<BackgroundDeliveryStage>.Continuation

    if #available(iOS 15.0, *) {
      (stream, streamContinuation) = bundledBackgroundObservers(for: bundles)
    } else {
      (stream, streamContinuation) = backgroundObservers(for: bundles.lazy.flatMap { $0 })
    }

    let payloadListener = scope.task(priority: .userInitiated) {
      var bufferedPayloads: [BackgroundDeliveryPayload] = []
      var timer: Task<Void, Never>?

      defer {
        // If there is any accidential leftover payload, make the completion callback anyway.
        bufferedPayloads.forEach { $0.completion(.completed) }
        timer?.cancel()
      }

      for await stage in stream {
        switch stage {
        case let .received(payload):
          if Task.isCancelled {
            payload.completion(.completed)
            continue
          }

          bufferedPayloads.append(payload)
          VitalLogger.healthKit.info("buffered: \(payload)", source: "BgDelivery")

          if timer == nil {
            timer = Task(priority: .high) {
              // Throttle by 16ms
              // Catch as many parallel HealthKit observer callouts as possible.
              try? await Task.sleep(nanoseconds: NSEC_PER_MSEC * 16)
              streamContinuation.yield(.evaluate)
            }
          }

        case .evaluate:
          timer = nil
          let payloads = bufferedPayloads
          bufferedPayloads = []

          // Task is not cancelled — we must call the HealthKit completion handler irrespective of
          // the sync process outcome. This is to avoid triggering the "strike on 3rd missed delivery"
          // rule of HealthKit background delivery.
          //
          // Since we have fairly frequent delivery anyway, each of which will implicit retry from
          // where the last sync has left off, this unconfigurable exponential backoff retry
          // behaviour adds little to no value in maintaining data freshness.
          //
          // (except for the task cancellation redelivery expectation stated above).
          defer { payloads.forEach { $0.completion(.completed) } }

          let prioritizedResources = Set(payloads.flatMap(\.resources))
            .sorted(by: { $0.wrapped.priority < $1.wrapped.priority })
          let syncsConcurrently = AppStateTracker.shared.state.status == .foreground

          VitalLogger.healthKit.info(
            "dequeued: \(prioritizedResources); will sync \(syncsConcurrently ? "concurrent" : "serially")",
            source: "BgDelivery"
          )

          guard let deliveryDeadline = payloads.map(\.deadline).min() else {
            continue
          }

          let completed = await self.syncBackgroundDeliveryBatch(
            prioritizedResources,
            concurrently: syncsConcurrently,
            deadline: deliveryDeadline
          )

          if completed == false {
            VitalLogger.healthKit.info("cancelled at delivery deadline", source: "BgDelivery")
          }
        }
      }
    }

    guard let payloadListener else {
      streamContinuation.finish()
      return
    }

    self.backgroundDeliveryTask = BackgroundDeliveryTask(
      task: payloadListener,
      observedTypes: Set(bundles.flatMap { $0.map(\.identifier) }),
      sampleTypes: Set(bundles.lazy.flatMap { $0 }),
      activeResources: nil,
      streamContinuation: streamContinuation
    )

    VitalLogger.healthKit.info("did observe \(typesCount) types", source: "StartObservers")
  }

  func syncBackgroundDeliveryBatch(
    _ prioritizedResources: [RemappedVitalResource],
    concurrently: Bool,
    deadline: DispatchTime
  ) async -> Bool {
    guard let duration = backgroundSyncDuration(deadline: deadline, currentTime: .now()) else {
      return false
    }

    return await syncBackgroundDeliveryBatch(prioritizedResources, concurrently: concurrently) {
      try? await Task.sleep(nanoseconds: UInt64(duration * Double(NSEC_PER_SEC)))
    }
  }

  /// - parameter deadlineReached: Returns when the deadline is reached. Tests use it to reach
  ///   the deadline at a chosen point, rather than after a fixed time.
  func syncBackgroundDeliveryBatch(
    _ prioritizedResources: [RemappedVitalResource],
    concurrently: Bool,
    deadlineReached: @Sendable @escaping () async -> Void
  ) async -> Bool {
    let tags: Set<SyncContextTag> = [.healthKit]
    let containsWorkoutDelivery = prioritizedResources.contains { $0.wrapped == .workout }

    return await withDeadline(reached: deadlineReached) {
      if concurrently {
        await withTaskGroup(of: Void.self) { group in
          for resource in prioritizedResources {
            group.addTask {
              await self.sync(resource, tags)
            }
          }
        }
      } else {
        for resource in prioritizedResources {
          await self.sync(resource, tags)
        }
      }

      // Workout deliveries drain from the workout sync's post-sync hook. Use
      // unrelated deliveries to rescue previously queued durable stream work.
      if !containsWorkoutDelivery {
        await self.attemptPendingWorkoutStreamSync(tags)
      }

      await self.nudgeHistory(tags)
    }
  }

  private func scheduleBackgroundDeliveryRefresh() {
    scope.task(priority: .high) { @MainActor in
      try await self.backgroundDeliveryRegistration.acquire()
      defer { self.backgroundDeliveryRegistration.release() }

      // Before first unlock, sync state and applied frequencies read empty.
      guard
        self.protectedData.isAvailable,
        let task = self.backgroundDeliveryTask
      else { return }

      guard let activeResources = task.activeResources else {
        // Observers set up at launch, without a successful authorization check since. Their
        // frequencies are unknown until then, so retry failures at the last applied frequency.
        let failedSampleTypes = self.backgroundDeliveryEnablement.failures.intersection(task.sampleTypes)
        self.enableBackgroundDeliveryAtAppliedFrequency(for: failedSampleTypes)
        return
      }

      await self.enableBackgroundDelivery(for: task.sampleTypes, activeResources: activeResources)

      // Sign-out clears sync progress after cancelling this task.
      guard !Task.isCancelled else { return }
      self.recordBackgroundDeliveryProgress(for: task.sampleTypes, activeResources: activeResources)
    }
  }

  /// Records the registration of each active resource in sync progress, which is reported to
  /// the backend.
  @MainActor
  private func recordBackgroundDeliveryProgress(
    for sampleTypes: Set<HKSampleType>,
    activeResources: Set<RemappedVitalResource>
  ) {
    let appliedFrequencies = storage.appliedBackgroundDeliveryFrequencies

    var sampleTypesByBackfillType: [BackfillType: Set<HKSampleType>] = [:]
    for sampleType in sampleTypes {
      let resources = VitalHealthKitStore.sampleTypeToVitalResource(type: sampleType)
        .map(VitalHealthKitStore.remapResource)
        .filter(activeResources.contains)

      for resource in resources {
        sampleTypesByBackfillType[resource.wrapped.backfillType, default: []].insert(sampleType)
      }
    }

    let now = Date()
    var deliveries: [BackfillType: SyncProgress.BackgroundDelivery] = [:]

    for (backfillType, sampleTypes) in sampleTypesByBackfillType {
      // A failed registration leaves the earlier one in place, so its applied frequency still
      // holds. Disabling the earlier one is what removes the applied frequency.
      let registeredFrequencies = sampleTypes.compactMap { sampleType in
        appliedFrequencies[sampleType.identifier].flatMap(HKUpdateFrequency.init(rawValue:))
      }

      // A delivery of any of the sample types syncs the resource.
      let mostFrequent = registeredFrequencies.min { $0.rawValue < $1.rawValue }

      deliveries[backfillType] = SyncProgress.BackgroundDelivery(
        appliedFrequency: mostFrequent.flatMap { SyncProgress.BackgroundDeliveryFrequency($0) },
        updatedAt: now
      )
    }

    SyncProgressStore.shared.recordBackgroundDelivery(deliveries)
  }

  /// The frequency to register a sample type at: the most frequent of the frequencies configured
  /// for the active resources it feeds. Resources without a configured frequency do not count, so
  /// a resource sharing a sample type with a configured one is throttled with it. A sample type
  /// that no active resource configures registers at immediate.
  ///
  /// Supplementary types, e.g., heart rate read for workouts, do not feed a resource here, so
  /// their own resources' frequencies apply.
  func desiredBackgroundDeliveryFrequency(
    for sampleType: HKSampleType,
    activeResources: Set<RemappedVitalResource>,
    configuredFrequencies: BackgroundSyncFrequencies
  ) -> HKUpdateFrequency {
    let resources = VitalHealthKitStore.sampleTypeToVitalResource(type: sampleType)
      .map(VitalHealthKitStore.remapResource)
      .filter(activeResources.contains)

    let frequencies = resources.compactMap { resource -> HKUpdateFrequency? in
      switch configuredFrequencies[resource.wrapped.backfillType] {
      case nil:
        return nil
      case .hourly:
        return .hourly
      case .daily:
        return .daily
      }
    }

    return frequencies.min { $0.rawValue < $1.rawValue } ?? .immediate
  }

  @MainActor
  private func enableBackgroundDelivery(
    for sampleTypes: Set<HKSampleType>,
    activeResources: Set<RemappedVitalResource>
  ) async {
    let configuredFrequencies = storage.getLocalSyncState()?.backgroundSyncFrequencies ?? BackgroundSyncFrequencies()
    var appliedFrequencies = storage.appliedBackgroundDeliveryFrequencies

    for sampleType in sampleTypes {
      guard !Task.isCancelled else { return }
      let frequency = desiredBackgroundDeliveryFrequency(
        for: sampleType,
        activeResources: activeResources,
        configuredFrequencies: configuredFrequencies
      )
      let identifier = sampleType.identifier
      let appliedFrequency = appliedFrequencies[identifier] ?? HKUpdateFrequency.immediate.rawValue

      if appliedFrequency == frequency.rawValue && backgroundDeliveryRegisteredThisRun.contains(identifier) {
        continue
      }

      let attemptID = backgroundDeliveryEnablement.beginAttempt(for: sampleType)
      let description = "\(sampleType.shortenedIdentifier); frequency = \(frequency.logDescription)"
      // Older SDKs registered at immediate without recording the frequency.
      if appliedFrequency != frequency.rawValue {
        let (success, failure): (Bool, Error?) = await withCheckedContinuation { continuation in
          store.disableBackgroundDelivery(sampleType) { success, failure in
            continuation.resume(returning: (success, failure))
          }
        }
        guard failure == nil && success else {
          backgroundDeliveryEnablement.recordResult(succeeded: false, for: sampleType, attemptID: attemptID)
          VitalLogger.healthKit.error("failed to disable: \(description); error = \(String(describing: failure))", source: "EnableBgDelivery")
          continue
        }
        appliedFrequencies.removeValue(forKey: identifier)
        storage.appliedBackgroundDeliveryFrequencies = appliedFrequencies
        backgroundDeliveryRegisteredThisRun.remove(identifier)
      }

      // Register on the first refresh of this run even when the frequency matches, since
      // delivery may have stopped across a relaunch.
      let (success, failure): (Bool, Error?) = await withCheckedContinuation { continuation in
        store.enableBackgroundDelivery(sampleType, frequency) { success, failure in
          continuation.resume(returning: (success, failure))
        }
      }
      let succeeded = failure == nil && success
      backgroundDeliveryEnablement.recordResult(succeeded: succeeded, for: sampleType, attemptID: attemptID)
      guard succeeded else {
        VitalLogger.healthKit.error("failed: \(description); error = \(String(describing: failure))", source: "EnableBgDelivery")
        continue
      }

      appliedFrequencies[identifier] = frequency.rawValue
      storage.appliedBackgroundDeliveryFrequencies = appliedFrequencies
      backgroundDeliveryRegisteredThisRun.insert(identifier)
      VitalLogger.healthKit.info("enabled: \(description)", source: "EnableBgDelivery")
    }
  }

  /// Enablement commonly fails when the app is launched in the background before first unlock.
  func retryBackgroundDeliveryEnablementOnUnlock(notificationCenter: NotificationCenter = .default) {
    notificationCenter.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)
      .sink { [weak self] _ in
        self?.retryFailedBackgroundDeliveryEnablement()
      }
      .store(in: &cancellables)
  }

  /// Catches up on work skipped before first unlock, if the SDK launched before it.
  func resumeSyncOnUnlock() {
    let isAvailable = protectedData.isAvailable(orOnceAvailable: { [weak self] in
      self?.resumeSyncDeferredUntilUnlock()
    })

    if isAvailable {
      VitalLogger.healthKit.info("available at launch", source: "ProtectedData")
    }
  }

  /// Catches up on work skipped before first unlock: observers that could not be set up because
  /// authorization was undetermined, sync state revalidation, and deferred resource syncs.
  func resumeSyncDeferredUntilUnlock() {
    // `connectionStatus` reads sync state, which read empty before first unlock.
    _connectionStatusDidChange.send(())

    guard isSignedIn else {
      return
    }

    scope.task(priority: .high) {
      _ = try await self.getLocalSyncState()
    }

    if backgroundDeliveryEnabled.value == true {
      scope.task(priority: .high) {
        try await self.checkBackgroundUpdates(isBackgroundEnabled: true)
      }
    }

    syncDeferredResources()
  }

  /// Syncs the resources whose sync was skipped before first unlock.
  func syncDeferredResources() {
    guard isSignedIn else {
      return
    }

    let resources = resourcesDeferredUntilUnlock.drain()

    guard !resources.isEmpty else {
      return
    }

    VitalLogger.healthKit.info("syncing \(resources.count) deferred resources", source: "ProtectedData")

    scope.task(priority: .high) {
      await self.withUIKitBackgroundTask("vital-sync-deferred-until-unlock") {
        for resource in resources {
          await self.sync(resource, [.maintenanceTask])
        }
      }
    }
  }

  /// The in-memory configuration outlives sign-out, so check the Core SDK status as well.
  private var isSignedIn: Bool {
    self.configuration.isNil() == false && isCoreSignedIn()
  }

  /// Enables background delivery for the given sample types at their last applied frequency.
  ///
  /// Synchronous, so that it can run during app launch. Skipped before first unlock, when the
  /// applied frequencies read empty: HealthKit keeps earlier registrations, and the refresh after
  /// unlock registers each type at its configured frequency.
  @MainActor
  private func enableBackgroundDeliveryAtAppliedFrequency(for sampleTypes: some Sequence<HKSampleType>) {
    guard protectedData.isAvailable else {
      VitalLogger.healthKit.info("deferring enablement until first unlock", source: "EnableBgDelivery")
      return
    }

    let appliedFrequencies = storage.appliedBackgroundDeliveryFrequencies
    let enablement = backgroundDeliveryEnablement

    for sampleType in sampleTypes {
      // Older SDKs registered at immediate without recording the frequency.
      let frequency = appliedFrequencies[sampleType.identifier].flatMap(HKUpdateFrequency.init(rawValue:)) ?? .immediate
      let description = "\(sampleType.shortenedIdentifier); frequency = \(frequency.logDescription)"
      let attemptID = enablement.beginAttempt(for: sampleType)

      store.enableBackgroundDelivery(sampleType, frequency) { success, failure in
        let succeeded = failure == nil && success
        enablement.recordResult(succeeded: succeeded, for: sampleType, attemptID: attemptID)

        guard succeeded else {
          VitalLogger.healthKit.error("failed: \(description); error = \(String(describing: failure))", source: "EnableBgDelivery")
          return
        }

        VitalLogger.healthKit.info("enabled at launch: \(description)", source: "EnableBgDelivery")
      }
    }
  }

  /// Retries background delivery enablement that failed earlier, without touching the observer
  /// queries, which are still running.
  func retryFailedBackgroundDeliveryEnablement() {
    // Background delivery may have been turned off since, e.g., by sign-out.
    guard backgroundDeliveryEnabled.value == true else {
      return
    }

    let failedSampleTypes = backgroundDeliveryEnablement.failures

    guard !failedSampleTypes.isEmpty else {
      return
    }

    // Failed types are not marked as registered in this run, so the refresh retries exactly those,
    // at their configured frequency.
    VitalLogger.healthKit.info("retrying \(failedSampleTypes.count) sample types", source: "EnableBgDelivery")
    scheduleBackgroundDeliveryRefresh()
  }

  /// The background delivery state of the sample types observed for the backfill type, for display.
  ///
  /// Empty if background delivery is not configured, or no observed sample type feeds the backfill type.
  func backgroundDeliveryStates(
    for backfillType: BackfillType
  ) -> [HKSampleType: BackgroundDeliveryEnablement.State] {
    guard backgroundDeliveryEnabled.value == true else {
      return [:]
    }

    return backgroundDeliveryEnablement.states.filter { sampleType, _ in
      let resources = VitalHealthKitStore.sampleTypeToVitalResource(type: sampleType)
      return resources.contains { $0.backfillType == backfillType }
    }
  }

  /// The frequency each sample type in `backgroundDeliveryStates(for:)` is registered at, for display.
  /// Sample types not registered are left out.
  func appliedBackgroundDeliveryFrequencies(
    for backfillType: BackfillType
  ) -> [HKSampleType: SyncProgress.BackgroundDeliveryFrequency] {
    let appliedFrequencies = storage.appliedBackgroundDeliveryFrequencies
    var frequencies: [HKSampleType: SyncProgress.BackgroundDeliveryFrequency] = [:]

    for sampleType in backgroundDeliveryStates(for: backfillType).keys {
      let frequency = appliedFrequencies[sampleType.identifier]
        .flatMap(HKUpdateFrequency.init(rawValue:))
        .flatMap { SyncProgress.BackgroundDeliveryFrequency($0) }

      frequencies[sampleType] = frequency
    }

    return frequencies
  }

  /// The frequency configured for the backfill type in the cached sync state, for display.
  func configuredBackgroundDeliveryFrequency(for backfillType: BackfillType) -> SyncProgress.BackgroundDeliveryFrequency {
    let configuredFrequencies = storage.getLocalSyncState()?.backgroundSyncFrequencies
    return SyncProgress.BackgroundDeliveryFrequency(configuredFrequencies?[backfillType])
  }

  // We can only register handlers once, and this must happen before the app finishes launching.
  func registerProcessingTaskHandlers() {
    let scheduler = BGTaskScheduler.shared
    let declaredBgTasks = Set(Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String] ?? [])

    if declaredBgTasks.contains(processingTaskIdentifier) {
      scheduler.register(forTaskWithIdentifier: processingTaskIdentifier, using: nil) { task in
        VitalLogger.healthKit.info("begin", source: "ProcessingTask")
        let execution = ExpiringTaskExecution()

        guard VitalClient.status.contains(.signedIn) else {
          VitalLogger.healthKit.info("not signed in", source: "ProcessingTask")
          task.setTaskCompleted(success: true)
          VitalLogger.healthKit.info("ended", source: "ProcessingTask")
          return
        }

        // Schedule the next invocation before starting this one. The future retry remains
        // pending even if the system expires the current task.
        self.submitProcessingTasks()

        task.expirationHandler = {
          VitalLogger.healthKit.info("expired", source: "ProcessingTask")
          execution.expire()
          SyncProgressStore.shared.flush()
        }

        let handle = self.scope.task(priority: .userInitiated) {
          var succeeded = false
          defer {
            if let success = execution.complete(success: succeeded && Task.isCancelled == false) {
              task.setTaskCompleted(success: success)
            }
            VitalLogger.healthKit.info("ended", source: "ProcessingTask")
          }

          let state = try await authorizationState(store: self.store)

          SyncProgressStore.shared.recordSystem(state.activeResources, .backgroundProcessingTask)

          await withTaskGroup(of: Void.self) { group in
            for resource in state.activeResources {
              group.addTask {
                await self.sync(resource, [.processingTask])
              }
            }
          }

          await self.nudgeHistory([.processingTask])

          guard Task.isCancelled == false, execution.isExpired == false else {
            return
          }

          succeeded = true
        } onCancel: {
          if let success = execution.complete(success: false) {
            task.setTaskCompleted(success: success)
            VitalLogger.healthKit.info("ended", source: "ProcessingTask")
          }
        }

        execution.installCancellation { handle?.cancel() }
      }
    }
  }

  func submitProcessingTasksIfNeeded() async {
    let scheduler = BGTaskScheduler.shared
    let declaredBgTasks = Set(Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String] ?? [])

    guard declaredBgTasks.contains(processingTaskIdentifier) else { return }

    let requests = await scheduler.pendingTaskRequests()
    if requests.contains(where: { $0.identifier == processingTaskIdentifier }) {
      VitalLogger.healthKit.info("found existing", source: "ProcessingTask")
      return
    }

    submitProcessingTasks()
  }

  func submitProcessingTasks() {
    let scheduler = BGTaskScheduler.shared
    let declaredBgTasks = Set(Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String] ?? [])

    if declaredBgTasks.contains(processingTaskIdentifier) {
      let request = BGProcessingTaskRequest(identifier: processingTaskIdentifier)

      request.requiresExternalPower = true
      request.requiresNetworkConnectivity = true

      // Processing Tasks should be at minimum 6 hours apart
      request.earliestBeginDate = Date().addingTimeInterval(3600 * 6)

      do {
        try scheduler.submit(request)
        VitalLogger.healthKit.info("submitted", source: "ProcessingTask")

      } catch let error {
        VitalLogger.healthKit.info("submission failed: \(error)", source: "ProcessingTask")
      }
    }
  }

  /// HKObserverQuery does not callout at app launch on resources that have no data.
  /// Rescue these resources by checking their persisted sync state and durable work.
  func scheduleUnnotifiedResourceRescue() {
    let rescueDeadline = backgroundSyncDeadline()

    scope.task { @MainActor in
      // 1 seconds after app launch or Ask
      try await Task.sleep(nanoseconds: 1 * NSEC_PER_SEC)

      let state = try await authorizationState(store: self.store)
      let connectionStatus = self.connectionStatus
      let connectionActive = connectionStatus == .connected || connectionStatus == .autoConnect

      let knownSyncingResources = SyncProgressReporter.shared.syncingResources()
      let progress = SyncProgressStore.shared.get()

      var unnotifiedResources = state.activeResources.filter { resource in
        guard let resourceProgress = progress.backfillTypes[resource.wrapped.backfillType] else {
          // Doesn't even show up in `SyncProgress.resources`
          return true
        }
        // OR has no sync attempt
        // OR has errored
        // History retries on its own, so only the daily lane decides whether to rescue.
        guard let lastStatus = resourceProgress.latestDailySync?.lastStatus else {
          return true
        }

        if lastStatus.isInProgress {
          // The persisted SyncProgress could say in progress. But the resource sync might not be
          // actually active in the current process. e.g. the process was terminated or crashed
          // while the sync was progressing.
          //
          // Cross-check with the in-process syncing resource set from SyncProgressReporter.
          return !knownSyncingResources.contains(resource.wrapped)
        }

        return lastStatus == .error || lastStatus == .cancelled
        || lastStatus == .timedOut || lastStatus == .started || lastStatus == .deprioritized
        || (connectionActive && (lastStatus == .connectionPaused || lastStatus == .connectionDestroyed))
      }

      let workoutStream = VitalHealthKitStore.remapResource(.workoutStream)
      unnotifiedResources.remove(workoutStream)
      let resourcesToRescue = unnotifiedResources
      let activeResources = state.activeResources
      let completed = await self.withDeadline(rescueDeadline) {
        await self.withUIKitBackgroundTask("vital-unnotified-resource-rescue") {
          // Rescue these resources
          for resource in resourcesToRescue {
            await self.sync(resource, [.maintenanceTask])
          }

          let hasPendingWorkoutStreamWork = await self.workoutStreamWorklist
            .snapshot()
            .isEmpty == false
          let rescueWorkoutStream = activeResources.contains(workoutStream)
            && hasPendingWorkoutStreamWork
          if rescueWorkoutStream {
            VitalLogger.healthKit.info("rescuing pending workout stream worklist", source: "Sync")
            await self.attemptPendingWorkoutStreamSync([.maintenanceTask])
          }

          await self.nudgeHistory([.maintenanceTask])
        }
      }

      if completed == false {
        VitalLogger.healthKit.info("cancelled at rescue deadline", source: "Sync")
      }
    }
  }

  @available(iOS 15.0, *)
  private func bundledBackgroundObservers(
    for typesBundle: Set<[HKSampleType]>
  ) -> (AsyncStream<BackgroundDeliveryStage>, AsyncStream<BackgroundDeliveryStage>.Continuation) {

    var _continuation: AsyncStream<BackgroundDeliveryStage>.Continuation!

    let stream = AsyncStream<BackgroundDeliveryStage> { continuation in
      _continuation = continuation

      var queries: [HKObserverQuery] = []
      let pending = PendingDeliveries()

      for typesToObserve in typesBundle {

        let descriptors = typesToObserve.map {
          HKQueryDescriptor(sampleType: $0, predicate: nil)
        }

        let query = HKObserverQuery(queryDescriptors: descriptors) { query, sampleTypes, handler, error in

          // The completion handler must be called on every path: HealthKit backs off background
          // delivery after missed calls. Errors are expected when the device is locked.
          guard error == nil else {
            VitalLogger.healthKit.error("observer errored for \(typesToObserve.map(\.shortenedIdentifier)); error = \(String(describing: error)).", source: "HealthKit")
            handler()
            return
          }

          // Check this after checking error, because sampleTypes is usually nil when error is
          // populated.
          guard let sampleTypes = sampleTypes else {
            VitalLogger.healthKit.error("unexpected callout with no sample type", source: "HealthKit")
            handler()
            return
          }

          // It appears that the iOS 15+ HKObserverQuery might pass us `HKSampleType`s that is
          // outside the conditions we specified via `descriptors`. Filter out any unsolicited types
          // before proceeding.
          let filteredSampleTypes = sampleTypes.intersection(typesToObserve)

          if filteredSampleTypes.isEmpty {
            handler()
          } else {

            let matches = Set(filteredSampleTypes.flatMap(VitalHealthKitStore.sampleTypeToVitalResource(type:)))
            let remapped = Set(matches.map(VitalHealthKitStore.remapResource))
              .sorted(by: { $0.wrapped.priority < $1.wrapped.priority })

            guard let payload = pending.payload(resources: remapped, handler: handler) else {
              VitalLogger.healthKit.info("observers replaced; completed callout", source: "HealthKit")
              return
            }
            VitalLogger.healthKit.info("notified: \(payload)", source: "HealthKit")

            continuation.yield(.received(payload))

            SyncProgressStore.shared.recordSystem(
              remapped,
              healthkitCalloutEventType(AppStateTracker.shared.state.status)
            )
          }
        }

        queries.append(query)
        store.execute(query)
      }

      /// If the task is cancelled, make sure we clean up the existing queries
      continuation.onTermination = { @Sendable [queries] _ in
        queries.forEach { query in
          self.store.stop(query)
        }

        // Payloads buffered in the stream are dropped with it.
        pending.close()
      }
    }

    return (stream, _continuation)
  }

  private func backgroundObservers(
    for sampleTypes: some Sequence<HKSampleType>
  ) -> (AsyncStream<BackgroundDeliveryStage>, AsyncStream<BackgroundDeliveryStage>.Continuation) {
    var _continuation: AsyncStream<BackgroundDeliveryStage>.Continuation!

    let stream = AsyncStream<BackgroundDeliveryStage> { continuation in
      _continuation = continuation

      var queries: [HKObserverQuery] = []
      let pending = PendingDeliveries()

      for sampleType in sampleTypes {
        let query = HKObserverQuery(sampleType: sampleType, predicate: nil) { query, handler, error in

          // The completion handler must be called on every path: HealthKit backs off background
          // delivery after missed calls. Errors are expected when the device is locked.
          guard error == nil else {
            VitalLogger.healthKit.error("observer errored for \(sampleType.shortenedIdentifier); error = \(String(describing: error)).", source: "HealthKit")
            handler()
            return
          }

          let matches = Set(VitalHealthKitStore.sampleTypeToVitalResource(type: sampleType))
          let remapped = Set(matches.map(VitalHealthKitStore.remapResource))
            .sorted(by: { $0.wrapped.priority < $1.wrapped.priority })

          VitalLogger.healthKit.info("notified: \(remapped.map(\.wrapped.logDescription).joined(separator: ","))", source: "HealthKit")

          guard let payload = pending.payload(resources: remapped, handler: handler) else {
            VitalLogger.healthKit.info("observers replaced; completed callout", source: "HealthKit")
            return
          }
          VitalLogger.healthKit.info("notified: \(payload)", source: "HealthKit")

          continuation.yield(.received(payload))

          SyncProgressStore.shared.recordSystem(
            remapped,
            healthkitCalloutEventType(AppStateTracker.shared.state.status)
          )
        }

        queries.append(query)
        store.execute(query)
      }

      /// If the task is cancelled, make sure we clean up the existing queries
      continuation.onTermination = { @Sendable [queries] _ in
        queries.forEach { query in
          self.store.stop(query)
        }

        // Payloads buffered in the stream are dropped with it.
        pending.close()
      }
    }

    return (stream, _continuation)
  }

  public func syncData() {
    guard AppStateTracker.shared.state.status == .foreground else {
      VitalLogger.healthKit.info("ignored syncData; app is not foreground", source: "ManualSync")
      return
    }

    scope.task(priority: .high) {
      let state = try await authorizationState(store: self.store)
      self.syncData(for: state.activeResources.map(\.wrapped))
    }
  }

  public func syncData(for resources: [VitalResource]) {
    guard AppStateTracker.shared.state.status == .foreground else {
      VitalLogger.healthKit.info("ignored syncData(for:); app is not foreground", source: "ManualSync")
      return
    }

    let remappedResources = Set(resources.map(VitalHealthKitStore.remapResource(_:)))

    scope.task(priority: .high) { @MainActor in
      let started = await self.withUIKitBackgroundTask(
        "vital-manual-sync",
        runWithoutAssertion: false
      ) {
        await withTaskGroup(of: Void.self) { group in
          for resource in remappedResources {
            group.addTask {
              await self.sync(resource, [.manual])
            }
          }
        }

        await self.nudgeHistory([.manual])
      }

      if started == false {
        VitalLogger.healthKit.info(
          "ignored scheduled sync; foreground assertion unavailable",
          source: "ManualSync"
        )
      }
    }
  }

  /// Sign-out clears the configuration, so that the Health SDK is not configured on the next launch.
  func clearStoredConfiguration() {
    do {
      try configurationStore.set(nil)
    } catch let error {
      VitalLogger.healthKit.error("failed to clear configuration: \(error)", source: "Reset")
    }
  }

  func resetAutoSync() async {
    VitalLogger.healthKit.info("begin", source: "Reset")

    await scope.cancel()

    VitalLogger.healthKit.info("cancelled outstanding tasks", source: "Reset")

    // Forget failures before disabling, so that a retry cannot re-enable delivery afterwards.
    await MainActor.run {
      backgroundDeliveryEnablement.reset()
    }
    await store.disableAllBackgroundDelivery()

    // Keep the cancelled scope installed until foreground-visible state is cleared.
    // Syncs deferred until first unlock belong to the signed-out user.
    _ = resourcesDeferredUntilUnlock.drain()

    await MainActor.run {
      history.reset()
      backgroundDeliveryTask = nil
      backgroundDeliveryRegisteredThisRun = []
      backgroundDeliveryEnabled.set(value: false)
      SyncProgressStore.shared.clear()
      storage.clean()
      scope = SupervisorScope()
    }

    VitalLogger.healthKit.info("done", source: "Reset")
  }

  func getLocalSyncState(
    syncID: SyncProgress.SyncID? = nil,
    forceRemoteCheck: Bool = false
  ) async throws -> LocalSyncState {
    // Before first unlock, a missing state would be mistaken for a new connection.
    // Public callers, e.g. `connect()`, see the same error as other operations before first
    // unlock. Sync records it as an expected failure.
    guard protectedData.isAvailable else {
      throw VitalJWTAuthError.keychainInaccessible
    }

    // If we have a LocalSyncState with valid TTL, return it.
    if
      let state = storage.getLocalSyncState(),
      forceRemoteCheck == false && state.expiresAt > Date()
    {
      try checkSyncState(state)
      return state
    }

    guard backendSyncStateParkingLot.tryTo(.enable) else {
      try await backendSyncStateParkingLot.parkIfNeeded()

      // Try again. A forced check must not settle for the state revalidated by the other caller,
      // which may predate the caller's own change, e.g. in `connect()` or `disconnect()`.
      return try await getLocalSyncState(syncID: syncID, forceRemoteCheck: forceRemoteCheck)
    }

    defer { _ = backendSyncStateParkingLot.tryTo(.disable) }

    // Double check if a LocalSyncState could have already been computed concurrently
    // between getLocalSyncState() and tryTo(.enable).
    if
      let state = storage.getLocalSyncState(),
      forceRemoteCheck == false && state.expiresAt > Date()
    {
      try checkSyncState(state)
      return state
    }

    if let syncID = syncID {
      VitalLogger.healthKit.info("revalidating", source: "LocalSyncState")
      SyncProgressStore.shared.recordSync(syncID, .revalidatingSyncState)
    }

    let previousState = storage.getLocalSyncState()
    let configuration = await configuration.get()

    let authState = try await authorizationState(store: self.store)
    let grantedPermissions = grantedPermissions(from: authState.askedPermissions)

    switch configuration.connectionPolicy {
    case .autoConnect:
      // Make sure a connection is automatically created or reinstated.
      try await vitalClient.checkConnectedSource(.appleHealthKit, grantedPermissions)

    case .explicit:
      // The sdkStateSync() call will report status=error if the connection has been destroyed
      // by the Junction API. So no action to take here.
      break
    }

    let now = Date()
    let proposedStart = Date.dateAgo(now, days: configuration.numberOfDaysToBackFill)

    let backendState = try await vitalClient.sdkStateSync(
      UserSDKSyncStateBody(
        tzinfo: TimeZone.current.identifier,
        requestStartDate: proposedStart,
        requestEndDate: now,
        grantedPermissions: grantedPermissions
      )
    )

    let state = LocalSyncState(
      status: backendState.status,

      historicalStageAnchor: previousState?.historicalStageAnchor ?? now,
      defaultDaysToBackfill: previousState?.defaultDaysToBackfill ?? configuration.numberOfDaysToBackFill,
      teamDataPullPreferences: previousState?.teamDataPullPreferences ?? backendState.pullPreferences,

      ingestionStart: backendState.ingestionStart ?? previousState?.ingestionStart ?? .distantPast,

      // The query upper bound (end date for historical & daily) is normally open-ended.
      // In other words, `ingestionEnd` is typically nil.
      //
      // The only exception is if an ingestion end was set, in which case the most up-to-date
      // ingestion end date dictates the query upper bound.
      ingestionEnd: backendState.requestEndDate,

      perDeviceActivityTS: backendState.perDeviceActivityTs ?? false,

      // When we should revalidate the LocalSyncState again.
      expiresAt: Date().addingTimeInterval(Double(backendState.expiresIn ?? 14400)),

      reportingInterval: backendState.reportingInterval ?? previousState?.reportingInterval,
      params: backendState.healthKitParams ?? UserSDKHealthKitParams.default,
      sampleQueryHistory: previousState?.sampleQueryHistory ?? true,
      backgroundSyncFrequencies: backendState.backgroundSyncFrequency ?? BackgroundSyncFrequencies()
    )

    try storage.setLocalSyncState(state)
    scheduleBackgroundDeliveryRefresh()
    _connectionStatusDidChange.send(())

    try checkSyncState(state)

    return state
  }

  private func checkSyncState(_ state: LocalSyncState) throws {
    switch state.status {
    case .paused:
      VitalLogger.healthKit.info("connection is paused", source: "LocalSyncState")
      throw VitalHealthKitClientError.connectionPaused

    case .error:
      VitalLogger.healthKit.info("connection is destroyed", source: "LocalSyncState")
      throw VitalHealthKitClientError.connectionDestroyed

    case .active, nil:
      break
    }
  }

  private func withDeadline(
    _ deadline: DispatchTime,
    operation: @Sendable @escaping () async -> Void
  ) async -> Bool {
    guard let duration = backgroundSyncDuration(
      deadline: deadline,
      currentTime: .now()
    ) else {
      return false
    }

    return await withDeadline(
      reached: { try? await Task.sleep(nanoseconds: UInt64(duration * Double(NSEC_PER_SEC))) },
      operation: operation
    )
  }

  /// Runs `operation`, and cancels it once `reached` returns.
  /// - returns: Whether `operation` completed before the deadline.
  private func withDeadline(
    reached: @Sendable @escaping () async -> Void,
    operation: @Sendable @escaping () async -> Void
  ) async -> Bool {
    return await withTaskGroup(of: Bool.self, returning: Bool.self) { group in
      group.addTask {
        await operation()
        return true
      }
      group.addTask {
        await reached()
        return false
      }

      let completed = await group.next() ?? true
      group.cancelAll()
      return completed
    }
  }

  @discardableResult
  func withUIKitBackgroundTask(
    _ name: String,
    runWithoutAssertion: Bool = true,
    operation: @Sendable @escaping () async -> Void
  ) async -> Bool {
    guard AppStateTracker.shared.state.status == .foreground else {
      if runWithoutAssertion {
        await operation()
      }
      return false
    }

    let taskName = "\(name)-\(UUID().uuidString.lowercased())"
    let cancellation = CancellationLatch()
    let osBackgroundTask = ProtectedBox<UIBackgroundTaskIdentifier>()
    let acquired = osBackgroundTask.startIfAvailable(taskName, expiration: {
      cancellation.cancel()
      SyncProgressStore.shared.flush()
    })
    guard acquired else {
      if runWithoutAssertion {
        await operation()
      }
      return false
    }
    VitalLogger.healthKit.info("started: \(taskName)", source: "UIKitBgTask")
    defer {
      osBackgroundTask.endIfNeeded()
      VitalLogger.healthKit.info("ended: \(taskName)", source: "UIKitBgTask")
    }

    let worker = Task {
      await operation()
    }
    cancellation.install { worker.cancel() }

    await withTaskCancellationHandler(operation: {
      await worker.value
    }, onCancel: {
      cancellation.cancel()
    })
    return true
  }

  func scheduleDeprioritizedResourceRetries() {
    scope.task(priority: .high) { @MainActor in
      guard AppStateTracker.shared.state.status == .foreground else {
        return
      }

      let deprioritized = SyncProgressStore.shared.get().backfillTypes
        .filter { $0.value.latestSync?.lastStatus == .deprioritized }
        .map { $0.key }
        .compactMap(VitalResource.init)
        .map(VitalHealthKitStore.remapResource(_:))
      let resources = Set(deprioritized)

      // Retry previously deprioritized resources.
      //
      // If their prerequisites still were not satisfied, they will re-enter
      // `syncDeprioritizedQueue` eventually.
      await self.withUIKitBackgroundTask("vital-deprioritized-retries") {
        await withTaskGroup(of: Void.self) { group in
          for resource in resources {
            group.addTask {
              await self.sync(resource, [])
            }
          }
        }

        await self.nudgeHistory([])
      }
    }
  }

  /// Ask for health data read and write permission from the user.
  ///
  /// The interactive permission prompt is managed by the operating system (Apple iOS). Vital SDK cannot customize
  /// its appearance or behaviour.
  ///
  /// The prompt only appears for resources being asked for the first time. iOS typically ignores any subsequent attempts,
  /// regardless of whether permission has been granted or denied during that first time. You will have to direct your users to
  /// either the Settings ap or the Apple Health app for reviewing and updating the permissions.
  ///
  /// - Parameter readPermissions: `VitalResource`s to request read permission for.
  /// - Parameter writePermissions: `VitalResource`s to request write permission for.
  /// - Parameter extraReadPermissions: Extra HealthKit object types whose read permissions should be requested in addition to the needs of Vital SDK.
  /// - Parameter extraWritePermissions: Extra HealthKit sample types whose write permissions should be requested in addition to the needs of Vital SDK.
  /// - Parameter dataTypeAllowlist: If not `nil`, only the specified data types would be requested. This applies to both
  ///   SDK originated requests as well as extra permissions you specified above.
  ///
  public func ask(
    readPermissions readResources: [VitalResource],
    writePermissions writeResource: [WritableVitalResource],
    extraReadPermissions: [HKObjectType] = [],
    extraWritePermissions: [HKSampleType] = [],
    dataTypeAllowlist: Set<HKObjectType>? = nil
  ) async -> PermissionOutcome {

    guard store.isHealthDataAvailable() else {
      return .healthKitNotAvailable
    }


    do {
      try await store.requestReadWriteAuthorization(readResources, writeResource, extraReadPermissions, extraWritePermissions, dataTypeAllowlist)

      let state = try await authorizationState(store: store)
      SyncProgressStore.shared.recordAsk(state.activeResources)
      SyncProgressStore.shared.flush()

      if let configuration = self.configuration.value {
        if configuration.connectionPolicy == .autoConnect {

          // We have gone through Ask successfully. Check if a connected source has been created.
          do {
            try await self.vitalClient.checkConnectedSource(.appleHealthKit, grantedPermissions(from: state.askedPermissions))

          } catch let error {
            VitalLogger.healthKit.info("proactive CS creation failed; error = \(error)", source: "Ask")
          }
        }

        try await checkBackgroundUpdates(
          isBackgroundEnabled: configuration.backgroundDeliveryEnabled
        )
        scheduleUnnotifiedResourceRescue()
      }

      return .success

    } catch is NothingToRequest {
      let message = "No data type to request due to data type allowlist"
      VitalLogger.healthKit.info("\(message)", source: "Ask")
      return .failure(message)

    } catch let error {
      return .failure(error.localizedDescription)
    }
  }

  @available(*, deprecated, message: "Use `permissionStatus(for:)`.")
  public func hasAskedForPermission(resource: VitalResource) -> Bool {
    store.authorizationStateSync([resource]).isActive[resource]!
  }

  public func permissionStatus(for resources: [VitalResource]) async throws -> [VitalResource: PermissionStatus] {
    let state = try await self.store.authorizationState(Set(resources))
    return state.isActive.mapValues { $0 ? PermissionStatus.asked : PermissionStatus.notAsked }
  }

  public static func healthKitRequirements(for resource: VitalResource) -> HealthKitObjectTypeRequirements {
    return toHealthKitTypes(resource: resource)
  }

  @available(*, deprecated, message:"Use `VitalHealthKitClient.shared.syncProgress`.")
  public func dateOfLastSync(for resource: VitalResource) -> Date? {
    return SyncProgressStore.shared.get().backfillTypes[resource.backfillType]?.latestDailySync?.end
  }
}

extension VitalHealthKitClient {

  /// The current connection status of the Health SDK.
  /// - seealso: `Configuration.connectionPolicy`
  public var connectionStatus: ConnectionStatus {
    switch configuration.value?.connectionPolicy {
    case .autoConnect, nil:
      return .autoConnect

    case .explicit:
      let state = storage.getLocalSyncState()
      switch state?.status {
      case .active:
        return .connected
      case .paused:
        return .connectionPaused
      case .error, nil:
        return .disconnected
      }
    }
  }

  public var connectionStatuses: AsyncStream<ConnectionStatus> {
    AsyncStream<ConnectionStatus> { continuation in
      let cancellable = connectionStatusPublisher()
        .sink { _ in continuation.finish() } receiveValue: { continuation.yield($0) }
      continuation.onTermination = { _ in cancellable.cancel() }
    }
  }

  public func connectionStatusPublisher() -> some Publisher<ConnectionStatus, Never> {
    Deferred { self._connectionStatusDidChange.prepend(()).map { _ in self.connectionStatus } }
  }

  /// Setup a HealthKit connection with this device.
  ///
  /// - precondition: You must configure the Health SDK to use `VitalHealthKitClient.ConnectionPolicy.explicit`.
  public func connect() async throws {
    let configuration = await configuration.get()

    guard configuration.connectionPolicy == .explicit else {
      throw VitalHealthKitClientError.disabledFeature("connect() only works with ConnectionPolicy.explicit.")
    }

    // Before first unlock, the outcome cannot be confirmed or applied to the sync state.
    // Fail before changing the connection on the backend.
    guard protectedData.isAvailable else {
      throw VitalJWTAuthError.keychainInaccessible
    }

    try await connectDisconnectParkingLot.semaphore.acquire()
    defer { connectDisconnectParkingLot.semaphore.release() }

    let authState = try await authorizationState(store: self.store)
    try await vitalClient.checkConnectedSource(.appleHealthKit, grantedPermissions(from: authState.askedPermissions))

    do {
      _ = try await getLocalSyncState(forceRemoteCheck: true)

      // Connection is created as expected.
      try await checkBackgroundUpdates(
        isBackgroundEnabled: configuration.backgroundDeliveryEnabled
      )
      scheduleUnnotifiedResourceRescue()

    } catch VitalHealthKitClientError.connectionDestroyed {
      throw VitalHealthKitClientError.sdkInvalidState("connection has been destroyed concurrently through the Junction API")

    } catch let error {
      // Passthrough other errors
      throw error
    }
  }

  /// Disconnect the active HealthKit connection on this device.
  ///
  /// - precondition: You must configure the Health SDK to use `VitalHealthKitClient.ConnectionPolicy.explicit`.
  public func disconnect() async throws {
    let configuration = await configuration.get()

    guard configuration.connectionPolicy == .explicit else {
      throw VitalHealthKitClientError.disabledFeature("disconnect() only works with ConnectionPolicy.explicit.")
    }

    // Before first unlock, the outcome cannot be confirmed or applied to the sync state.
    // Fail before changing the connection on the backend.
    guard protectedData.isAvailable else {
      throw VitalJWTAuthError.keychainInaccessible
    }

    try await connectDisconnectParkingLot.semaphore.acquire()
    defer { connectDisconnectParkingLot.semaphore.release() }

    try await vitalClient.deregisterProvider(.appleHealthKit)

    do {
      _ = try await getLocalSyncState(forceRemoteCheck: true)

      // Connection is still active unexpectedly.
      throw VitalHealthKitClientError.sdkInvalidState("connection has been re-instated concurrently by another SDK installation")

    } catch VitalHealthKitClientError.connectionDestroyed {
      // Connection is destroyed as expected
      await resetAutoSync()
      return

    } catch let error {
      // Passthrough other errors
      throw error
    }

  }

}

enum BackgroundDeliveryStage {
  case received(BackgroundDeliveryPayload)
  case evaluate
}

extension VitalHealthKitClient {
  public static func read(resource: VitalResource, startDate: Date, endDate: Date) async throws -> ProcessedResourceData? {

    let (data, _): (ProcessedResourceData?, [StoredAnchor]) = try await VitalHealthKit.read(
      resource: VitalHealthKitStore.remapResource(resource),
      healthKitStore:  HKHealthStore(),
      vitalStorage: VitalHealthKitStorage(storage: .debug),
      instruction: SyncInstruction(stage: .daily, query: startDate ..< endDate),
      options: ReadOptions()
    )

    return data
  }
}

#if WriteAPI
extension VitalHealthKitClient {
  public func write(input: DataInput, startDate: Date, endDate: Date) async throws -> Void {
    try await self.store.writeInput(input, startDate, endDate)
  }

  public static func write(input: DataInput, startDate: Date, endDate: Date) async throws -> Void {
    let store = HKHealthStore()
    try await VitalHealthKit.write(healthKitStore: store, dataInput: input, startDate: startDate, endDate: endDate)
  }
}
#endif

extension VitalHealthKitClient {
  /// Pause all synchronization, both automatic syncs and any manual `syncData(_:)` calls.
  ///
  /// - note: When unpausing, a sync is automatically triggered on all previously asked-for resources.
  public var pauseSynchronization: Bool {
    get { self.storage.shouldPauseSynchronization() }
    set {
      let oldValue = self.storage.shouldPauseSynchronization()
      self.storage.setPauseSynchronization(newValue)

      // Auto-trigger an asynchronous sync when we un-pause.
      if oldValue && !newValue {
        self.syncData()
      }
    }
  }

  public var syncProgress: SyncProgress {
    SyncProgressStore.shared.get()
  }

  public var syncProgresses: AsyncStream<SyncProgress> {
    AsyncStream<SyncProgress> { continuation in
      let cancellable = syncProgressPublisher()
        .sink { _ in continuation.finish() } receiveValue: { continuation.yield($0) }
      continuation.onTermination = { _ in cancellable.cancel() }
    }
  }

  public func syncProgressPublisher() -> some Publisher<SyncProgress, Never> {
    SyncProgressStore.shared.publisher()
  }

}

private func healthkitCalloutEventType(_ state: AppState.Status) -> SyncProgress.SystemEventType {
  switch state {
  case .background:
    return .healthKitCalloutBackground
  case .foreground:
    return .healthKitCalloutForeground
  case .launching:
    return .healthKitCalloutAppLaunching
  case .terminating:
    return .healthKitCalloutAppTerminating
  }
}

extension SyncProgressStore {
  func recordError(
    _ syncID: SyncProgress.SyncID,
    _ error: any Error,
    context: String
  ) {
    let errorSummary = "\(context) \(summarizeError(error))"

    var status = SyncProgress.SyncStatus.error

    if let error = error as? HKError {
      if error.code == .errorDatabaseInaccessible {
        // Device is locked. Sync fails expectedly.
        status = .expectedError
      }

    } else if let error = error as? VitalKeychainError {
      if case .interactionNotAllowed = error {
        // Device is locked. Sync fails expectedly.
        status = .expectedError
      }

    } else if let error = error as? VitalJWTAuthError {
      if case .keychainInaccessible = error {
        // Device is locked. Sync fails expectedly.
        status = .expectedError
      }

    } else if let error = error as? VitalHealthKitClientError {
      if case .connectionPaused = error {
        // Connection is paused. Sync fails expectedly.
        status = .connectionPaused

      } else if case .connectionDestroyed = error {
        status = .connectionDestroyed
      }

    } else if let error = error as? VitalClient.Error {
      if case .notConfigured = error {
        // SDK is not configured or is being reset due to sign-out. Sync fails expectedly.
        status = .expectedError
      }
    }

    recordSync(syncID, status, errorDetails: errorSummary)
    VitalLogger.healthKit.error("\(status) \(errorSummary)", source: "Sync")
  }
}

extension SyncProgress.BackgroundDeliveryFrequency {
  init?(_ frequency: HKUpdateFrequency) {
    switch frequency {
    case .immediate:
      self = .immediate
    case .hourly:
      self = .hourly
    case .daily:
      self = .daily
    case .weekly:
      self = .weekly
    @unknown default:
      return nil
    }
  }

  /// A resource without a configured frequency is not throttled.
  init(_ frequency: BackgroundSyncFrequency?) {
    switch frequency {
    case nil:
      self = .immediate
    case .hourly:
      self = .hourly
    case .daily:
      self = .daily
    }
  }
}

private extension HKUpdateFrequency {
  var logDescription: String {
    switch self {
    case .immediate: return "immediate"
    case .hourly: return "hourly"
    case .daily: return "daily"
    case .weekly: return "weekly"
    @unknown default: return "\(rawValue)"
    }
  }
}
