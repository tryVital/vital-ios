import HealthKit
@_spi(VitalSDKInternals) import VitalCore
import os

struct RemappedVitalResource: Hashable, CustomStringConvertible {
  let wrapped: VitalResource

  var description: String {
    return wrapped.logDescription
  }
}

struct ReadOptions {
  var sleepContextBounds: Range<Date>?
  var timeZone: TimeZone?
  var perDeviceActivityTS: Bool
  var sleepDataAllowlist: AppAllowlist
  var queryChunkSizes: UserSDKHealthKitQueryChunkSizes
  var workoutStream: Bool
  var workoutHeartRate: Bool
  var workoutStreamConcurrency: Int
  var workoutStreamLane: SyncLane

  internal init(
    perDeviceActivityTS: Bool = false,
    sleepDataAllowlist: AppAllowlist = .specific(AppIdentifier.defaultsleepDataAllowlist),
    queryChunkSizes: UserSDKHealthKitQueryChunkSizes = UserSDKHealthKitParams.default.queryChunkSizesForeground,
    workoutStream: Bool = UserSDKHealthKitParams.default.workoutStream,
    workoutHeartRate: Bool = UserSDKHealthKitParams.default.workoutHeartRate,
    workoutStreamConcurrency: Int = UserSDKHealthKitParams.default.workoutStreamConcurrency,
    sleepContextBounds: Range<Date>? = nil,
    timeZone: TimeZone? = nil,
    workoutStreamLane: SyncLane = .rolling
  ) {
    self.sleepContextBounds = sleepContextBounds
    self.timeZone = timeZone
    self.perDeviceActivityTS = perDeviceActivityTS
    self.sleepDataAllowlist = sleepDataAllowlist
    self.queryChunkSizes = queryChunkSizes
    self.workoutStream = workoutStream
    self.workoutHeartRate = workoutHeartRate
    self.workoutStreamConcurrency = workoutStreamConcurrency
    self.workoutStreamLane = workoutStreamLane
  }
}

struct Predicates: @unchecked Sendable {
  let wrapped: [NSPredicate]

  init(_ predicates: [NSPredicate]) {
    self.wrapped = predicates
  }

  func withHeartRateZone(_ range: Range<Double>) -> Predicates {
    let unit = HKUnit.count().unitDivided(by: .minute())
    return Predicates(wrapped + [
      HKQuery.predicateForQuantitySamples(
        with: .greaterThanOrEqualTo,
        quantity: HKQuantity(unit: unit, doubleValue: range.lowerBound)
      ),
      HKQuery.predicateForQuantitySamples(
        with: .lessThan,
        quantity: HKQuantity(unit: unit, doubleValue: range.upperBound)
      ),
    ])
  }
}

struct NothingToRequest: Error {}

struct VitalHealthKitStore {
  var isHealthDataAvailable: () -> Bool
  
  var requestReadWriteAuthorization: ([VitalResource], [WritableVitalResource], [HKObjectType], [HKSampleType], Set<HKObjectType>?) async throws -> Void

  var authorizationState: (Set<VitalResource>) async throws -> AuthorizationState
  var authorizationStateSync: (Set<VitalResource>) -> AuthorizationState
  var authorizationStateForHealthKitTypes: (Set<HKObjectType>) async throws -> [HKObjectType: HKAuthorizationStatus]

  var writeInput: (DataInput, Date, Date) async throws -> Void
  var readResource: (RemappedVitalResource, SyncInstruction, AnchorStorage, ReadOptions) async throws -> (ProcessedResourceData?, [StoredAnchor])

  var enableBackgroundDelivery: (HKObjectType, HKUpdateFrequency, @escaping (Bool, Error?) -> Void) -> Void
  var disableBackgroundDelivery: () async -> Void
  
  var execute: (HKObserverQuery) -> Void
  var stop: (HKObserverQuery) -> Void
}

typealias AuthorizationState = (
  isActive: [VitalResource: Bool],
  isObjectTypeActive: [HKObjectType: HKAuthorizationStatus],
  determined: Set<HKObjectType>
)

extension VitalHealthKitStore {
  static func remapResource(_ resource: VitalResource) -> RemappedVitalResource {
    // Remap individual resources to their composite version
    switch resource {
    case 
        .individual(.bodyFat), .individual(.weight), .individual(.leanBodyMass),
        .individual(.waistCircumference), .individual(.bodyMassIndex):
      return RemappedVitalResource(wrapped: .body)

    case .individual(.exerciseTime):
      return RemappedVitalResource(wrapped: .activity)

    default:
      break
    }

    // No remapping
    return RemappedVitalResource(wrapped: resource)
  }

  static func sampleTypeToVitalResource(type: HKSampleType) -> [VitalResource] {
    switch type {
      case
        HKQuantityType.quantityType(forIdentifier: .bodyMass)!,
      HKQuantityType.quantityType(forIdentifier: .bodyFatPercentage)!,
      HKQuantityType.quantityType(forIdentifier: .bodyMassIndex)!,
      HKQuantityType.quantityType(forIdentifier: .leanBodyMass)!,
      HKQuantityType.quantityType(forIdentifier: .waistCircumference)!:

      return [type.toIndividualResource, .body]

      case HKQuantityType.quantityType(forIdentifier: .height)!:
        return [.profile]

      case HKSampleType.workoutType():
        return [.workout]

      case HKSampleType.categoryType(forIdentifier: .sleepAnalysis):
        return [.sleep]

      case
        HKSampleType.quantityType(forIdentifier: .activeEnergyBurned)!,
        HKSampleType.quantityType(forIdentifier: .basalEnergyBurned)!,
        HKSampleType.quantityType(forIdentifier: .stepCount)!,
        HKSampleType.quantityType(forIdentifier: .flightsClimbed)!,
        HKSampleType.quantityType(forIdentifier: .distanceWalkingRunning)!,
        HKSampleType.quantityType(forIdentifier: .distanceWheelchair)!,
        HKSampleType.quantityType(forIdentifier: .pushCount)!,
        HKSampleType.quantityType(forIdentifier: .vo2Max)!,
        HKSampleType.quantityType(forIdentifier: .appleExerciseTime)!:

      return [type.toIndividualResource, .activity]

      case HKSampleType.quantityType(forIdentifier: .bloodGlucose)!:
        return [.vitals(.glucose)]

      case HKSampleType.quantityType(forIdentifier: .oxygenSaturation)!:
        return [.vitals(.bloodOxygen)]

      case
        HKSampleType.quantityType(forIdentifier: .bloodPressureSystolic)!,
        HKSampleType.quantityType(forIdentifier: .bloodPressureDiastolic)!:
        return [.vitals(.bloodPressure)]

      case HKSampleType.quantityType(forIdentifier: .heartRate)!:
        return [.vitals(.heartRate)]

      case HKSampleType.quantityType(forIdentifier: .heartRateVariabilitySDNN)!:
        return [.vitals(.heartRateVariability)]

      case HKSampleType.quantityType(forIdentifier: .dietaryWater)!:
        return [.nutrition(.water)]

      case HKSampleType.quantityType(forIdentifier: .dietaryCaffeine)!:
        return [.nutrition(.caffeine)]

      case HKSampleType.categoryType(forIdentifier: .mindfulSession)!:
        return [.vitals(.mindfulSession)]


    case
      HKCategoryType.categoryType(forIdentifier: .menstrualFlow)!,
      HKCategoryType.categoryType(forIdentifier: .cervicalMucusQuality)!,
      HKCategoryType.categoryType(forIdentifier: .intermenstrualBleeding)!,
      HKCategoryType.categoryType(forIdentifier: .ovulationTestResult)!,
      HKCategoryType.categoryType(forIdentifier: .sexualActivity)!:
      return [.menstrualCycle]

    case HKSampleType.quantityType(forIdentifier: .bodyTemperature)!:
      return [.vitals(.temperature)]

    case HKSampleType.quantityType(forIdentifier: .respiratoryRate)!:
      return [.vitals(.respiratoryRate)]

    case
      HKQuantityType.quantityType(forIdentifier: .dietaryBiotin)!,
      HKQuantityType.quantityType(forIdentifier: .dietaryEnergyConsumed)!,
      HKQuantityType.quantityType(forIdentifier: .dietaryCarbohydrates)!,
      HKQuantityType.quantityType(forIdentifier: .dietaryFiber)!,
      HKQuantityType.quantityType(forIdentifier: .dietarySugar)!,
      HKQuantityType.quantityType(forIdentifier: .dietaryFatTotal)!,
      HKQuantityType.quantityType(forIdentifier: .dietaryFatMonounsaturated)!,
      HKQuantityType.quantityType(forIdentifier: .dietaryFatPolyunsaturated)!,
      HKQuantityType.quantityType(forIdentifier: .dietaryFatSaturated)!,
      HKQuantityType.quantityType(forIdentifier: .dietaryCholesterol)!,
      HKQuantityType.quantityType(forIdentifier: .dietaryProtein)!,
      HKQuantityType.quantityType(forIdentifier: .dietaryVitaminA)!,
      HKQuantityType.quantityType(forIdentifier: .dietaryThiamin)!,
      HKQuantityType.quantityType(forIdentifier: .dietaryRiboflavin)!,
      HKQuantityType.quantityType(forIdentifier: .dietaryNiacin)!,
      HKQuantityType.quantityType(forIdentifier: .dietaryPantothenicAcid)!,
      HKQuantityType.quantityType(forIdentifier: .dietaryVitaminB6)!,
      HKQuantityType.quantityType(forIdentifier: .dietaryBiotin)!,
      HKQuantityType.quantityType(forIdentifier: .dietaryVitaminB12)!,
      HKQuantityType.quantityType(forIdentifier: .dietaryVitaminC)!,
      HKQuantityType.quantityType(forIdentifier: .dietaryVitaminD)!,
      HKQuantityType.quantityType(forIdentifier: .dietaryVitaminE)!,
      HKQuantityType.quantityType(forIdentifier: .dietaryVitaminK)!,
      HKQuantityType.quantityType(forIdentifier: .dietaryFolate)!,
      HKQuantityType.quantityType(forIdentifier: .dietaryCalcium)!,
      HKQuantityType.quantityType(forIdentifier: .dietaryChloride)!,
      HKQuantityType.quantityType(forIdentifier: .dietaryIron)!,
      HKQuantityType.quantityType(forIdentifier: .dietaryMagnesium)!,
      HKQuantityType.quantityType(forIdentifier: .dietaryPhosphorus)!,
      HKQuantityType.quantityType(forIdentifier: .dietaryPotassium)!,
      HKQuantityType.quantityType(forIdentifier: .dietarySodium)!,
      HKQuantityType.quantityType(forIdentifier: .dietaryZinc)!,
      HKQuantityType.quantityType(forIdentifier: .dietaryChromium)!,
      HKQuantityType.quantityType(forIdentifier: .dietaryCopper)!,
      HKQuantityType.quantityType(forIdentifier: .dietaryIodine)!,
      HKQuantityType.quantityType(forIdentifier: .dietaryManganese)!,
      HKQuantityType.quantityType(forIdentifier: .dietaryMolybdenum)!,
      HKQuantityType.quantityType(forIdentifier: .dietarySelenium)!:
      return [.meal]

    case
      HKCategoryType.categoryType(forIdentifier: .irregularHeartRhythmEvent)!,
      HKCategoryType.categoryType(forIdentifier: .lowHeartRateEvent)!,
      HKCategoryType.categoryType(forIdentifier: .highHeartRateEvent)!:
      return [.heartRateAlert]

    case HKSampleType.categoryType(forIdentifier: .appleStandHour)!:
      return [.standHour]

    case HKSampleType.quantityType(forIdentifier: .appleStandTime)!:
      return [.standDuration]

    case HKSampleType.quantityType(forIdentifier: .forcedExpiratoryVolume1)!:
      return [.forcedExpiratoryVolume1]

    case HKSampleType.quantityType(forIdentifier: .forcedVitalCapacity)!:
      return [.forcedVitalCapacity]

    case HKSampleType.quantityType(forIdentifier: .peakExpiratoryFlowRate)!:
      return [.peakExpiratoryFlowRate]

    case HKSampleType.quantityType(forIdentifier: .inhalerUsage)!:
      return [.inhalerUsage]

    case HKSampleType.quantityType(forIdentifier: .numberOfTimesFallen)!:
      return [.fall]

    case HKSampleType.quantityType(forIdentifier: .uvExposure)!:
      return [.uvExposure]

    case HKSampleType.categoryType(forIdentifier: .handwashingEvent)!:
      return [.handwashing]

    case HKSampleType.quantityType(forIdentifier: .basalBodyTemperature)!:
      return [.basalBodyTemperature, .menstrualCycle]

    case HKElectrocardiogramType.electrocardiogramType():
      return [.electrocardiogram]

    default:
      if #available(iOS 15.0, *) {
        switch type {
        case
          HKCategoryType.categoryType(forIdentifier: .contraceptive)!,
          HKCategoryType.categoryType(forIdentifier: .pregnancyTestResult)!,
          HKCategoryType.categoryType(forIdentifier: .progesteroneTestResult)!:
          return [.menstrualCycle]
        default:
          break
        }
      }


      if #available(iOS 16.0, *) {
        switch type {
        case
          HKCategoryType.categoryType(forIdentifier: .persistentIntermenstrualBleeding)!,
          HKCategoryType.categoryType(forIdentifier: .prolongedMenstrualPeriods)!,
          HKCategoryType.categoryType(forIdentifier: .irregularMenstrualCycles)!,
          HKCategoryType.categoryType(forIdentifier: .infrequentMenstrualCycles)!:
          return [.menstrualCycle]


        case
          HKQuantityType.quantityType(forIdentifier: .atrialFibrillationBurden)!:
          return [.afibBurden]

        case HKQuantityType.quantityType(forIdentifier: .heartRateRecoveryOneMinute):
          return [.heartRateRecoveryOneMinute]

        default:
          break
        }
      }

      if #available(iOS 17.0, *) {
        switch type {
        case HKSampleType.quantityType(forIdentifier: .timeInDaylight)!:
          return [.daylightExposure]
        default:
          break
        }
      }

      if #available(iOS 18.0, *) {
        switch type {
        case HKCategoryType.categoryType(forIdentifier: .sleepApneaEvent)!:
          return [.sleepApneaAlert]
        case HKQuantityType.quantityType(forIdentifier: .appleSleepingBreathingDisturbances)!:
          return [.sleepBreathingDisturbance]
        default:
          break
        }
      }

      fatalError("\(String(describing: type)) is not supported. This is a developer error")
    }
  }
  
  static var live: VitalHealthKitStore {
    let store = HKHealthStore()
    let queue = DispatchQueue(label: "io.tryvital.VitalHealth.HealthKitAuthorizationChecks", qos: .userInteractive)

    let authorizationState: (Set<VitalResource>) async throws -> AuthorizationState = { resources in
      let resourceRequirements = Dictionary(uniqueKeysWithValues: resources.map { ($0, toHealthKitTypes(resource: $0)) })
      let allObjectTypes = Set(resourceRequirements.values.flatMap { $0.allObjectTypes })

      let status: [HKObjectType: HKAuthorizationStatus] = try await withCancellationAwareContinuation { continuation in
        // It seems there is a non-zero chance that authorizationStatus and
        // getRequestStatusForAuthorization would be stuck on older devices within HealthKit
        // on semaphores related to XPC and entitlements checking.
        //
        // So avoid doing these checks on the main thread and Swift Concurrency cooperative thread pool.
        // We fallback to good old GCD, and request userInteractive QoS for the queue.
        checkAuthorizationStatus(for: allObjectTypes, store: store, continuation: continuation, executingOn: queue)
      }

      var determined: Set<HKObjectType> = []

      let isActive = resourceRequirements.mapValues { requirements in
        requirements.isResourceActive { objectType in

          switch status[objectType]! {
          case .notDetermined:
            return false

          case .sharingDenied, .sharingAuthorized:
            determined.insert(objectType)
            return true

          @unknown default:
            return false
          }
        }
      }

      return (isActive, status, determined)
    }

    let authorizationStateForHealthKitTypes: (Set<HKObjectType>) async throws -> [HKObjectType: HKAuthorizationStatus] = { types in
      return try await withCancellationAwareContinuation { continuation in
        checkAuthorizationStatus(for: types, store: store, continuation: continuation, executingOn: queue)
      }
    }

    let authorizationStateSync: (Set<VitalResource>) -> AuthorizationState = { resources in
      let resourceRequirements = Dictionary(uniqueKeysWithValues: resources.map { ($0, toHealthKitTypes(resource: $0)) })
      let allObjectTypes = Set(resourceRequirements.values.flatMap { $0.allObjectTypes })

      var determined: Set<HKObjectType> = []

      let status = Dictionary(uniqueKeysWithValues: allObjectTypes.map { ($0, store.authorizationStatus(for: $0)) })
      let isActive = resourceRequirements.mapValues { requirements in
        requirements.isResourceActive { objectType in

          switch status[objectType]! {
          case .notDetermined:
            return false

          case .sharingDenied, .sharingAuthorized:
            determined.insert(objectType)
            return true

          @unknown default:
            return false
          }
        }
      }

      return (isActive, status, determined)
    }

    return .init {
      HKHealthStore.isHealthDataAvailable()
    } requestReadWriteAuthorization: { readResources, writeResources, extraReadTypes, extraWriteTypes, allowlist in
      var readTypes = Set(
        readResources
        .map(toHealthKitTypes)
        .flatMap(\.allObjectTypes)
      ).union(extraReadTypes)

      var writeTypes = Set(
        writeResources
        .map(\.toResource)
        .map(toHealthKitTypes)
        .flatMap(\.allObjectTypes)
        .compactMap { $0 as? HKSampleType }
      ).union(extraWriteTypes)

      if let allowlist = allowlist {
        readTypes = readTypes.filter(allowlist.contains)
        writeTypes = writeTypes.filter(allowlist.contains)
      }

      if readTypes.isEmpty && writeTypes.isEmpty {
        // Nothing to request
        // Early out since requestAuthorization would throw NSException otherwise.
        throw NothingToRequest()
      }

      if #available(iOS 15.0, *) {
        try await store.requestAuthorization(toShare: writeTypes, read: readTypes)
      } else {
        try await store.__requestAuthorization(toShare: writeTypes, read: readTypes)
      }
      
    } authorizationState: { resources in
      return try await authorizationState(resources)

    } authorizationStateSync: { resources in
      return authorizationStateSync(resources)

    } authorizationStateForHealthKitTypes: { types in
      return try await authorizationStateForHealthKitTypes(types)

    } writeInput: { (dataInput, startDate, endDate) in
      try await write(
        healthKitStore: store,
        dataInput: dataInput,
        startDate: startDate,
        endDate: endDate
      )
    } readResource: { (resource, instruction, storage, options) in
      try await read(
        resource: resource,
        healthKitStore: store,
        vitalStorage: storage,
        instruction: instruction,
        options: options
      )
    } enableBackgroundDelivery: { (type, frequency, completion) in
      store.enableBackgroundDelivery(for: type, frequency: frequency, withCompletion: completion)
    } disableBackgroundDelivery: {
      try? await store.disableAllBackgroundDelivery()
    } execute: { query in
      store.execute(query)
    } stop: { query in
      store.stop(query)
    }
  }
  
  static var debug: VitalHealthKitStore {
    return .init {
      return true
    } requestReadWriteAuthorization: { _, _, _, _, _ in
      return
    } authorizationState: { resources in
      (Dictionary(uniqueKeysWithValues: resources.map { ($0, true) }), [:], [])
    } authorizationStateSync: { resources in
      (Dictionary(uniqueKeysWithValues: resources.map { ($0, true) }), [:], [])
    } authorizationStateForHealthKitTypes: { _ in
      [:]
    } writeInput: { (dataInput, startDate, endDate) in
      return
    } readResource: { _,_,_, _  in
      return (ProcessedResourceData.timeSeries(.glucose([])), [])
    } enableBackgroundDelivery: { _, _, _ in
      return
    } disableBackgroundDelivery: {
      return
    } execute: { _ in
      return
    } stop: { _ in
      return
    }
  }
}

struct VitalClientProtocol {
  var post: (
    _ data: ProcessedResourceData,
    _ stage: TaggedPayload.Stage,
    _ provider: Provider.Slug,
    _ timeZone: TimeZone,
    _ isFinalChunk: Bool,
    _ prioritizedWindow: SDKPrioritizedWindow?,
    _ historicalPullID: UUID?
  ) async throws -> Void
  var checkConnectedSource: (Provider.Slug, [String]?) async throws -> Void
  var sdkStateSync: (UserSDKSyncStateBody) async throws -> UserSDKSyncStateResponse
  var sdkStartHistoricalStage: (UserSDKHistoricalStageBeginBody) async throws -> UUID?
  var deregisterProvider: (Provider.Slug) async throws -> Void
  /// Reports a skipped historical window with an empty upload to the resource's endpoint.
  var postFailedWindow: (
    _ data: ProcessedResourceData,
    _ stage: TaggedPayload.Stage,
    _ timeZone: TimeZone,
    _ isFinalChunk: Bool,
    _ prioritizedWindow: SDKPrioritizedWindow?,
    _ historicalPullID: UUID?,
    _ failedWindow: SDKFailedWindow
  ) async throws -> Void
}

extension VitalClientProtocol {
  static var live: VitalClientProtocol {
    .init { data, stage, provider, timeZone, isFinalChunk, prioritizedWindow, historicalPullID in
      switch data {
        case let .summary(summaryData):
          try await VitalClient.shared.summary.post(
            summaryData,
            stage: stage,
            provider: provider,
            timeZone: timeZone,
            isFinalChunk: isFinalChunk,
            prioritizedWindow: prioritizedWindow,
            historicalPullID: historicalPullID
          )
        case let .timeSeries(timeSeriesData):
          try await VitalClient.shared.timeSeries.post(
            timeSeriesData,
            stage: stage,
            provider: provider,
            timeZone: timeZone,
            isFinalChunk: isFinalChunk,
            prioritizedWindow: prioritizedWindow,
            historicalPullID: historicalPullID
          )
      }
    } checkConnectedSource: { provider, grantedPermissions in
      try await VitalClient.shared.checkConnectedSource(for: provider, grantedPermissions: grantedPermissions)
    } sdkStateSync: { requestBody in
      try await VitalClient.shared.user.sdkStateSync(body: requestBody)
    } sdkStartHistoricalStage: { body in
      try await VitalClient.shared.user.sdkStartHistoricalStage(body: body)
    } deregisterProvider: { provider in
      try await VitalClient.shared.user.deregisterProvider(provider: provider)
    } postFailedWindow: { data, stage, timeZone, isFinalChunk, prioritizedWindow, historicalPullID, failedWindow in
      switch data {
      case let .summary(summaryData):
        try await VitalClient.shared.summary.post(
          summaryData,
          stage: stage,
          provider: .appleHealthKit,
          timeZone: timeZone,
          isFinalChunk: isFinalChunk,
          prioritizedWindow: prioritizedWindow,
          historicalPullID: historicalPullID,
          failedWindow: failedWindow
        )

      case let .timeSeries(timeSeriesData):
        try await VitalClient.shared.timeSeries.post(
          timeSeriesData,
          stage: stage,
          provider: .appleHealthKit,
          timeZone: timeZone,
          isFinalChunk: isFinalChunk,
          prioritizedWindow: prioritizedWindow,
          historicalPullID: historicalPullID,
          failedWindow: failedWindow
        )
      }
    }
  }
  
  static var debug: VitalClientProtocol {
    .init { _, _, _, _, _, _, _ in
      return ()
    } checkConnectedSource: { _, _ in
      return
    } sdkStateSync: { _ in
      fatalError()
    } sdkStartHistoricalStage: { _ in
      return UUID()
    } deregisterProvider: { _ in
      fatalError()
    } postFailedWindow: { _, _, _, _, _, _, _ in
      return ()
    }
  }
}

struct StatisticsQueryDependencies {
  enum Granularity {
    case hourly
    case daily
  }

  /// Compute statistics at the specified granularity over the given time interval.
  ///
  /// Note that the time interval `Range<Date>` is end exclusive. This is because both the HealthKit query predicate
  /// and the resulting statistics use end-exclusive time intervals as well.
  var executeStatisticalQuery: (HKQuantityType, Range<Date>, Granularity, HKStatisticsOptions?) async throws -> [VitalStatistics]

  var executeSingleStatisticsQuery: (HKQuantityType, Range<Date>, HKStatisticsOptions, Predicates) async throws -> HKStatistics?

  static var debug: StatisticsQueryDependencies {
    return .init { _, _, _, _ in
      fatalError()
    } executeSingleStatisticsQuery: { _, _, _, _ in
      fatalError()
    }
  }
  
  static func live(
    healthKitStore: HKHealthStore
  ) -> StatisticsQueryDependencies {
    return .init { type, queryInterval, granularity, options in

      // %@ <= %K AND %K < %@
      // Exclusive end as per Apple documentation
      // https://developer.apple.com/documentation/healthkit/hkquery/1614771-predicateforsampleswithstartdate#discussion
      let predicate = HKQuery.predicateForSamples(
        withStart: queryInterval.lowerBound,
        end: queryInterval.upperBound,
        options: []
      )

      let shortID = type.shortenedIdentifier
      let signpost = VitalLogger.Signpost.begin(name: "statsMulti", description: shortID)
      defer { signpost.end() }

      let intervalComponents: DateComponents
      switch granularity {
      case .hourly:
        intervalComponents = DateComponents(hour: 1)
      case .daily:
        intervalComponents = DateComponents(day: 1)
      }

      // While we are interested in the contributing sources, we should not use
      // the `separateBySource` option, as we want HealthKit to provide
      // final statistics points that are merged from all data sources.
      //
      // We will issue a separate HKSourceQuery to lookup the contributing
      // sources.
      let query = HKStatisticsCollectionQuery(
        quantityType: type,
        quantitySamplePredicate: predicate,
        options: options ?? type.idealStatisticalQueryOptions,
        anchorDate: queryInterval.lowerBound,
        intervalComponents: intervalComponents
      )

      @Sendable func handle(
        _ collection: HKStatisticsCollection?,
        error: Error?,
        continuation: CancellableQueryHandle<[VitalStatistics]>.Continuation
      ) {

        guard let collection = collection else {
          guard let error = error else {
            continuation.resume(
              throwing: VitalHealthKitClientError.healthKitInvalidState(
                "HKStatisticsCollectionQuery returns neither a result set nor an error."
              )
            )
            return
          }

          handleHealthKitError(
            error: error,
            noDataRepresentation: { [] },
            continuation: continuation,
            source: "statsMulti,\(shortID)"
          )

          return
        }

        let values: [HKStatistics] = collection.statistics().filter { entry in
          // We perform a HKStatisticsCollectionQuery w/o strictStartDate and strictEndDate in
          // order to have aggregates matching numbers in the Health app.
          //
          // However, a caveat is that HealthKit can often return incomplete statistics point
          // outside the query interval we specified. While including samples astriding the
          // bounds would desirably contribute to stat points we are interested in, as a byproduct,
          // of the bucketing process (in our case, hourly buckets), HealthKit would also create
          // stat points from the unwanted portion of these samples.
          //
          // These unwanted stat points must be explicitly discarded, since they are not backed by
          // the complete set of samples within their representing time interval (as they are
          // rightfully excluded by the query interval we specified).
          //
          // Since both `queryInterval` and HKStatistics start..<end are end-exclusive, we only
          // need to test the start to filter out said unwanted entries.
          //
          // e.g., Given queryInterval = 23-02-03T01:00 ..< 23-02-04T01:00
          //        statistics[0]: 23-02-03T00:00 ..< 23-02-03T01:00 ❌
          //        statistics[1]: 23-02-03T01:00 ..< 23-02-03T02:00 ✅
          //        statistics[2]: 23-02-03T02:00 ..< 23-02-03T03:00 ✅
          //        ...
          //       statistics[23]: 23-02-03T23:00 ..< 23-02-04T00:00 ✅
          //       statistics[24]: 23-02-04T00:00 ..< 23-02-04T01:00 ✅
          //       statistics[25]: 23-02-04T01:00 ..< 23-02-04T02:00 ❌
          queryInterval.contains(entry.startDate)
        }

        let unit = QuantityUnit(.init(rawValue: type.identifier))

        let vitalStatistics = values.compactMap { statistics in
          VitalStatistics(statistics: statistics, unit: unit, type: type, options: options)
        }

        continuation.resume(returning: vitalStatistics)
      }

      let handle = CancellableQueryHandle { continuation in
        query.initialResultsHandler = { query, collection, error in
          handle(collection, error: error, continuation: continuation)
        }
        return query
      }

      return try await handle.execute(in: healthKitStore)

    } executeSingleStatisticsQuery: { type, date, options, predicates in

      // %@ <= %K AND %K < %@
      // Exclusive end as per Apple documentation
      // https://developer.apple.com/documentation/healthkit/hkquery/1614771-predicateforsampleswithstartdate#discussion
      let predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
        HKQuery.predicateForSamples(
          withStart: date.lowerBound,
          end: date.upperBound,
          options: [.strictStartDate, .strictEndDate]
        )
      ] + predicates.wrapped)

      let shortID = type.shortenedIdentifier
      let signpost = VitalLogger.Signpost.begin(name: "statsSingle", description: shortID)
      defer { signpost.end() }

      let handle = CancellableQueryHandle<HKStatistics?> { continuation in
        HKStatisticsQuery(
          quantityType: type,
          quantitySamplePredicate: predicate,
          options: options
        ) { _, statistics, error in
          guard let statistics = statistics else {

            guard let error = error else {
              continuation.resume(
                throwing: VitalHealthKitClientError.healthKitInvalidState(
                  "HKStatisticsQuery returns neither a result set nor an error."
                )
              )
              return
            }

            handleHealthKitError(
              error: error,
              noDataRepresentation: { nil },
              continuation: continuation,
              source: "statsSingle,\(shortID)"
            )

            return
          }

          continuation.resume(with: .success(statistics))
        }
      }

      return try await handle.execute(in: healthKitStore)
    }
  }
}

final class CancellableQueryHandle<Result>: @unchecked Sendable {
  enum State {
    case idle
    case cancelled
    case completed
    case running(HKHealthStore, HKQuery, UnsafeContinuation<Result, any Error>)
  }

  private var state: State = .idle
  private let lock = NSLock()
  let queryFactory: (Continuation) -> HKQuery
  var watchdog: Task<Void, any Error>?
  let timeoutSeconds: UInt64

  init(timeoutSeconds: UInt64 = 20, _ queryFactory: @escaping (Continuation) -> HKQuery) {
    self.queryFactory = queryFactory
    self.timeoutSeconds = timeoutSeconds
  }

  deinit {
    cancel()
  }

  func execute(in store: HKHealthStore) async throws -> Result {
    try await withTaskCancellationHandler {
      try Task.checkCancellation()

      let result = try await withUnsafeThrowingContinuation { continuation in
        let query = queryFactory(Continuation(query: self))
        transition(to: .running(store, query, continuation))
      }

      return result

    } onCancel: {
      cancel()
    }
  }

  func cancel(with error: any Error = CancellationError()) {
    if let continuation = transition(to: .cancelled) {
      continuation.resume(throwing: error)
    }
  }

  @discardableResult
  private func transition(to newState: State) -> UnsafeContinuation<Result, any Error>? {
    let (doWork, continuation): ((() -> Void)?, UnsafeContinuation<Result, any Error>?) = lock.withLock {
      switch (state, newState) {
      case let (.idle, .running(store, query, _)):

        state = newState
        watchdog = Task { [timeoutSeconds, weak self] in
          try await Task.sleep(nanoseconds: NSEC_PER_SEC * timeoutSeconds)
          self?.cancel(with: TimeoutError())
        }
        store.execute(query)
        return (nil, nil)

      case 
        let (.running(store, query, continuation), .cancelled):

        state = newState
        watchdog?.cancel()
        store.stop(query)

        return (nil, continuation)

      case
        let (.running(_, _, continuation), .completed):

        state = newState
        watchdog?.cancel()

        return (nil, continuation)

      case
        let (.cancelled, .running(_, _, continuation)),
        let (.completed, .running(_, _, continuation)):

        // The handle is cancelled before it started running.
        // Don't start the query, but make sure the continuation is resumed with CancellationError.
        let doWork = { continuation.resume(throwing: CancellationError()) }
        return (doWork, nil)

      case (.completed, .cancelled), (.cancelled, .cancelled), (.idle, .cancelled):
        // Not illegal, can gracefully ignore
        return (nil, nil)

      case (.cancelled, .completed):
        // Not illgeal, can gracefully ignore
        // Any registered continuation would have been called backed already
        // during running -> cancelled|completed.
        return (nil, nil)

      case (.completed, .completed), (.running, .running), (.idle, .completed), (_, .idle):
        fatalError("Illegal CancellableQueryHandle state transition")
      }
    }

    doWork?()

    return continuation
  }

  struct Continuation: @unchecked Sendable {
    let query: CancellableQueryHandle<Result>

    func resume(with result: Swift.Result<Result, any Error>) {
      if let continuation = query.transition(to: .completed) {
        continuation.resume(with: result)
      }
    }

    func resume(returning value: Result) {
      resume(with: .success(value))
    }
    func resume(throwing error: any Error) {
      resume(with: .failure(error))
    }
  }
}

func checkAuthorizationStatus(
  for types: Set<HKObjectType>,
  store: HKHealthStore,
  continuation: CancellationAwareContinuation<[HKObjectType: HKAuthorizationStatus]>,
  executingOn queue: DispatchQueue
) {
  queue.async {
    var result = [HKObjectType: HKAuthorizationStatus]()
    for type in types {
      result[type] = store.authorizationStatus(for: type)
    }
    continuation.resume(returning: result)
  }
}

func handleHealthKitError<T>(
  error: any Error,
  noDataRepresentation: () -> T,
  continuation: CancellableQueryHandle<T>.Continuation,
  source: String,
  file: String = #fileID,
  function: String = #function,
  line: UInt = #line
) {
  let code = (error as? HKError)?.code

  switch code {
  case .errorNoData, .errorAuthorizationNotDetermined, .errorAuthorizationDenied:
    continuation.resume(returning: noDataRepresentation())
    VitalLogger.healthKit.info("no data or no authorization [\(code!.rawValue)]", source: source, file: file, function: function, line: line)

  case .errorInvalidArgument where error.localizedDescription.contains("no data source available"):
    // Treat this as no data
    continuation.resume(returning: noDataRepresentation())
    VitalLogger.healthKit.info("no data source [\(code!.rawValue)]", source: source, file: file, function: function, line: line)

  case .errorUserCanceled:
    continuation.resume(throwing: CancellationError())
    VitalLogger.healthKit.info("cancelled", source: source, file: file, function: function, line: line)

  default:
    continuation.resume(throwing: error)
    VitalLogger.healthKit.info("error: \(summarizeError(error))", source: source, file: file, function: function, line: line)
  }
}
