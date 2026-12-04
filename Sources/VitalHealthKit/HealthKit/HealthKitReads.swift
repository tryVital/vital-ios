import HealthKit
@_spi(VitalSDKInternals) import VitalCore

typealias SampleQueryHandler = (HKSampleQuery, [HKSample]?, Error?) -> Void
typealias AnchorQueryHandler = (HKAnchoredObjectQuery, [HKSample]?, [HKDeletedObject]?, HKQueryAnchor?, Error?) -> Void
typealias ActivityQueryHandler = (HKActivitySummaryQuery, [HKActivitySummary]?, Error?) -> Void

typealias SeriesSampleHandler = (HKQuantitySeriesSampleQuery, HKQuantity?, DateInterval?, HKQuantitySample?, Bool, Error?) -> Void

typealias StatisticsHandler = (HKStatisticsCollectionQuery, HKStatisticsCollection?, Error?) -> Void

typealias HourlyStatisticsResultHandler = (Result<[VitalStatistics], Error>) -> Void

let activityStatsDaysToLookback = 3

enum VitalHealthKitClientError: Error {
  case invalidInterval(Date, Date, context: StaticString)
  case invalidRemappedResource
  case connectionPaused
  case connectionDestroyed
  case healthKitInvalidState(String)
  case sdkInvalidState(String)
  case disabledFeature(String)
}

func read(
  resource: RemappedVitalResource,
  healthKitStore: HKHealthStore,
  vitalStorage: AnchorStorage,
  instruction: SyncInstruction,
  options: ReadOptions
) async throws -> (ProcessedResourceData?, [StoredAnchor]) {
  
  switch resource.wrapped {
    case .profile:
      let profilePayload = try await handleProfile(
        healthKitStore: healthKitStore,
        vitalStorage: vitalStorage
      )

      if let patch = profilePayload.profilePatch {
        return (.summary(.profile(patch)), profilePayload.anchors)
      } else {
        return (nil, [])
      }

    case .body:
      let payload = try await handleBody(
        healthKitStore: healthKitStore,
        vitalStorage: vitalStorage,
        instruction: instruction,
        options: options
      )
      
      return (payload.bodyPatch.map { .summary(.body($0)) }, payload.anchors)

    case .sleep:
      let payload = try await handleSleep(
        healthKitStore: healthKitStore,
        vitalStorage: vitalStorage,
        startDate: instruction.query.lowerBound,
        endDate: instruction.query.upperBound,
        options: options
      )
      
      return (.summary(.sleep(payload.sleepPatch)), payload.anchors)

    case .meal:
      let payload = try await handleMeal(
        healthKitStore: healthKitStore,
        vitalStorage: vitalStorage,
        startDate: instruction.query.lowerBound,
        endDate: instruction.query.upperBound
      )
      return (.summary(.meal(payload.mealPatch)), payload.anchors)
      
    case .activity:
      let payload = try await handleActivity(
        healthKitStore: healthKitStore,
        vitalStorage: vitalStorage,
        instruction: instruction,
        options: options
      )
      
      return (payload.activityPatch.map { .summary(.activity($0)) }, payload.anchors)

  case .menstrualCycle:
    let payload = try await handleMenstrualCycle(healthKitStore: healthKitStore, vitalStorage: vitalStorage, instruction: instruction)
    return (
      .summary(.menstrualCycle(MenstrualCyclePatch(cycles: payload.menstrualCycles))),
      payload.anchors
    )

    case .workout:
      let payload = try await handleWorkouts(
        healthKitStore: healthKitStore,
        vitalStorage: vitalStorage,
        startDate: instruction.query.lowerBound,
        endDate: instruction.query.upperBound,
        options: options
      )

      return (.summary(.workout(payload.workoutPatch)), payload.anchors)

    case .workoutStream:
      let payload = try await handleWorkoutStream(
        healthKitStore: healthKitStore,
        vitalStorage: vitalStorage,
        options: options
      )

      return (payload.workoutStreamPatch.map { .summary(.workoutStream($0)) }, payload.anchors)

    case .vitals(.bloodOxygen):
      let payload = try await handleTimeSeries(
        .oxygenSaturation,
        healthKitStore: healthKitStore,
        vitalStorage: vitalStorage,
        startDate: instruction.query.lowerBound,
        endDate: instruction.query.upperBound,
        options: options
      )

      return (.timeSeries(.bloodOxygen(payload.samples)), payload.anchors)

    case .vitals(.glucose):
      let payload = try await handleTimeSeries(
        .bloodGlucose,
        healthKitStore: healthKitStore,
        vitalStorage: vitalStorage,
        startDate: instruction.query.lowerBound,
        endDate: instruction.query.upperBound,
        options: options
      )
      
      return (.timeSeries(.glucose(payload.samples)), payload.anchors)
      
    case .vitals(.heartRate):
      let payload = try await handleTimeSeries(
        .heartRate,
        healthKitStore: healthKitStore,
        vitalStorage: vitalStorage,
        startDate: instruction.query.lowerBound,
        endDate: instruction.query.upperBound,
        options: options
      )
      
      return (.timeSeries(.heartRate(payload.samples)), payload.anchors)

    case .vitals(.heartRateVariability):
      let payload = try await handleTimeSeries(
        .heartRateVariabilitySDNN,
        healthKitStore: healthKitStore,
        vitalStorage: vitalStorage,
        startDate: instruction.query.lowerBound,
        endDate: instruction.query.upperBound,
        options: options
      )

      return (.timeSeries(.heartRateVariability(payload.samples)), payload.anchors)
      
    case .vitals(.bloodPressure):
      let payload = try await handleBloodPressure(
        healthKitStore: healthKitStore,
        vitalStorage: vitalStorage,
        startDate: instruction.query.lowerBound,
        endDate: instruction.query.upperBound,
        options: options
      )
      
      return (.timeSeries(.bloodPressure(payload.bloodPressure)), payload.anchors)
      
    case .nutrition(.water):
      let payload = try await handleTimeSeries(
        .dietaryWater,
        healthKitStore: healthKitStore,
        vitalStorage: vitalStorage,
        startDate: instruction.query.lowerBound,
        endDate: instruction.query.upperBound,
        options: options
      )
      
      return (.timeSeries(.nutrition(.water(payload.samples))), payload.anchors)

    case .nutrition(.caffeine):
      let payload = try await handleTimeSeries(
        .dietaryCaffeine,
        healthKitStore: healthKitStore,
        vitalStorage: vitalStorage,
        startDate: instruction.query.lowerBound,
        endDate: instruction.query.upperBound,
        options: options
      )

      return (.timeSeries(.nutrition(.caffeine(payload.samples))), payload.anchors)

    case .vitals(.mindfulSession):
      let payload = try await handleMindfulSessions(
        healthKitStore: healthKitStore,
        vitalStorage: vitalStorage,
        startDate: instruction.query.lowerBound,
        endDate: instruction.query.upperBound,
        options: options
      )

      return (.timeSeries(.mindfulSession(payload.samples)), payload.anchors)

  case .individual(.activeEnergyBurned):
    return try await handleActivityTimeseries(
      healthKitStore,
      vitalStorage,
      .activeEnergyBurned,
      instruction,
      transform: TimeSeriesData.caloriesActive,
      options: options
    )

  case .individual(.basalEnergyBurned):
    return try await handleActivityTimeseries(
      healthKitStore,
      vitalStorage,
      .basalEnergyBurned,
      instruction,
      transform: TimeSeriesData.caloriesBasal,
      options: options
    )

  case .individual(.steps):
    return try await handleActivityTimeseries(
      healthKitStore,
      vitalStorage,
      .stepCount,
      instruction,
      transform: TimeSeriesData.steps,
      options: options
    )

  case .individual(.distance):
    return try await handleActivityTimeseries(
      healthKitStore,
      vitalStorage,
      .distanceWalkingRunning,
      instruction,
      transform: TimeSeriesData.distance,
      options: options
    )

  case .individual(.floorsClimbed):
    return try await handleActivityTimeseries(
      healthKitStore,
      vitalStorage,
      .flightsClimbed,
      instruction,
      transform: TimeSeriesData.floorsClimbed,
      options: options
    )

  case .individual(.vo2Max):
    let payload = try await handleTimeSeries(
      .vo2Max,
      healthKitStore: healthKitStore,
      vitalStorage: vitalStorage,
      startDate: instruction.query.lowerBound,
      endDate: instruction.query.upperBound,
      options: options
    )
    return (.timeSeries(.vo2Max(payload.samples)), payload.anchors)

  case .vitals(.temperature):
    let payload = try await handleTimeSeries(
      .bodyTemperature,
      healthKitStore: healthKitStore,
      vitalStorage: vitalStorage,
      startDate: instruction.query.lowerBound,
      endDate: instruction.query.upperBound,
      options: options
    )

    return (.timeSeries(.temperature(payload.samples)), payload.anchors)

  case .vitals(.respiratoryRate):
    let payload = try await handleTimeSeries(
      .respiratoryRate,
      healthKitStore: healthKitStore,
      vitalStorage: vitalStorage,
      startDate: instruction.query.lowerBound,
      endDate: instruction.query.upperBound,
      options: options
    )

    return (.timeSeries(.respiratoryRate(payload.samples)), payload.anchors)


  case .electrocardiogram:
    let payload = try await handleElectrocardiogram(healthKitStore: healthKitStore, vitalStorage: vitalStorage, instruction: instruction, options: options)
    return (.summary(.electrocardiogram(payload.electrocardiograms)), payload.anchors)

  case .heartRateAlert:
    let payload = try await handleHeartRateAlerts(healthKitStore: healthKitStore, vitalStorage: vitalStorage, instruction: instruction, options: options)
    return (
      .timeSeries(.heartRateAlert(payload.samples)),
      payload.anchors
    )

  case .standHour:
    let payload = try await handleCategoryTimeSeries(
      .appleStandHour,
      healthKitStore: healthKitStore,
      vitalStorage: vitalStorage,
      startDate: instruction.query.lowerBound,
      endDate: instruction.query.upperBound,
      options: options
    )
    return (.timeSeries(.standHour(payload.samples)), payload.anchors)

  case .standDuration:
    let payload = try await handleTimeSeries(
      .appleStandTime,
      healthKitStore: healthKitStore,
      vitalStorage: vitalStorage,
      startDate: instruction.query.lowerBound,
      endDate: instruction.query.upperBound,
      options: options
    )

    return (.timeSeries(.standDuration(payload.samples)), payload.anchors)

   case .sleepApneaAlert:
     if #available(iOS 18.0, *){
       let payload = try await handleCategoryTimeSeries(
         .sleepApneaEvent,
         healthKitStore: healthKitStore,
         vitalStorage: vitalStorage,
         startDate: instruction.query.lowerBound,
         endDate: instruction.query.upperBound,
         options: options
       )
       return (.timeSeries(.sleepApneaAlert(payload.samples)), payload.anchors)
     }
    else {
      return (nil, [])
    }

  case .sleepBreathingDisturbance:
    if #available(iOS 18.0, *){
      let payload = try await handleTimeSeries(
        .appleSleepingBreathingDisturbances,
        healthKitStore: healthKitStore,
        vitalStorage: vitalStorage,
        startDate: instruction.query.lowerBound,
        endDate: instruction.query.upperBound,
        options: options
      )
      var samplesCopy = payload.samples
      for index in samplesCopy.indices {
        var sample = samplesCopy[index]
        let classification = HKAppleSleepingBreathingDisturbancesClassification(
          classifying: HKQuantity(unit: .count(), doubleValue: sample.value)
        )
        var metadata = sample.metadata ?? [:]
        switch classification {
        case .elevated:
          metadata["category"] = "elevated"
        case .notElevated:
          metadata["category"] = "not_elevated"
        case nil:
          break
        @unknown default:
          break
        }
        sample.metadata = metadata
        samplesCopy[index] = sample
      }

      return (.timeSeries(.sleepBreathingDisturbance(samplesCopy)), payload.anchors)
    }
    else {
      return (nil, [])
    }

  case .individual(.wheelchairPush):
    let payload = try await handleTimeSeries(
      .pushCount,
      healthKitStore: healthKitStore,
      vitalStorage: vitalStorage,
      startDate: instruction.query.lowerBound,
      endDate: instruction.query.upperBound,
      options: options
    )

    return (.timeSeries(.wheelchairPush(payload.samples)), payload.anchors)

  case .forcedExpiratoryVolume1:
    let payload = try await handleTimeSeries(
      .forcedExpiratoryVolume1,
      healthKitStore: healthKitStore,
      vitalStorage: vitalStorage,
      startDate: instruction.query.lowerBound,
      endDate: instruction.query.upperBound,
      options: options
    )

    return (.timeSeries(.forcedExpiratoryVolume1(payload.samples)), payload.anchors)

  case .forcedVitalCapacity:
    let payload = try await handleTimeSeries(
      .forcedVitalCapacity,
      healthKitStore: healthKitStore,
      vitalStorage: vitalStorage,
      startDate: instruction.query.lowerBound,
      endDate: instruction.query.upperBound,
      options: options
    )

    return (.timeSeries(.forcedVitalCapacity(payload.samples)), payload.anchors)

  case .peakExpiratoryFlowRate:
    let payload = try await handleTimeSeries(
      .peakExpiratoryFlowRate,
      healthKitStore: healthKitStore,
      vitalStorage: vitalStorage,
      startDate: instruction.query.lowerBound,
      endDate: instruction.query.upperBound,
      options: options
    )

    return (.timeSeries(.peakExpiratoryFlowRate(payload.samples)), payload.anchors)

  case .inhalerUsage:
    let payload = try await handleTimeSeries(
      .inhalerUsage,
      healthKitStore: healthKitStore,
      vitalStorage: vitalStorage,
      startDate: instruction.query.lowerBound,
      endDate: instruction.query.upperBound,
      options: options
    )

    return (.timeSeries(.inhalerUsage(payload.samples)), payload.anchors)

  case .fall:
    let payload = try await handleTimeSeries(
      .numberOfTimesFallen,
      healthKitStore: healthKitStore,
      vitalStorage: vitalStorage,
      startDate: instruction.query.lowerBound,
      endDate: instruction.query.upperBound,
      options: options
    )

    return (.timeSeries(.fall(payload.samples)), payload.anchors)

  case .uvExposure:
    let payload = try await handleTimeSeries(
      .uvExposure,
      healthKitStore: healthKitStore,
      vitalStorage: vitalStorage,
      startDate: instruction.query.lowerBound,
      endDate: instruction.query.upperBound,
      options: options
    )

    return (.timeSeries(.uvExposure(payload.samples)), payload.anchors)

  case .daylightExposure:
    if #available(iOS 17.0, *){
      let payload = try await handleTimeSeries(
        .timeInDaylight,
        healthKitStore: healthKitStore,
        vitalStorage: vitalStorage,
        startDate: instruction.query.lowerBound,
        endDate: instruction.query.upperBound,
        options: options
      )

    return (.timeSeries(.daylightExposure(payload.samples)), payload.anchors)
    }
    else {
      return (nil, [])
    }

  case .handwashing:
    let payload = try await handleCategoryTimeSeries(
      .handwashingEvent,
      healthKitStore: healthKitStore,
      vitalStorage: vitalStorage,
      startDate: instruction.query.lowerBound,
      endDate: instruction.query.upperBound,
      options: options
    )

    return (.timeSeries(.handwashing(payload.samples)), payload.anchors)

  case .basalBodyTemperature:
   let payload = try await handleTimeSeries(
     .basalBodyTemperature,
     healthKitStore: healthKitStore,
     vitalStorage: vitalStorage,
     startDate: instruction.query.lowerBound,
     endDate: instruction.query.upperBound,
     options: options
   )

   return (.timeSeries(.basalBodyTemperature(payload.samples)), payload.anchors)

  case .heartRateRecoveryOneMinute:
    if #available(iOS 16, *) {
      let payload = try await handleTimeSeries(
        .heartRateRecoveryOneMinute,
        healthKitStore: healthKitStore,
        vitalStorage: vitalStorage,
        startDate: instruction.query.lowerBound,
        endDate: instruction.query.upperBound,
        options: options
      )

      return (.timeSeries(.heartRateRecoveryOneMinute(payload.samples)), payload.anchors)
    } else {
      return (nil, [])
    }

  case .afibBurden:
    if #available(iOS 16.0, *) {
      let payload = try await handleTimeSeries(
        .atrialFibrillationBurden,
        healthKitStore: healthKitStore,
        vitalStorage: vitalStorage,
        startDate: instruction.query.lowerBound,
        endDate: instruction.query.upperBound,
        options: options
      )

      return (.timeSeries(.afibBurden(payload.samples)), payload.anchors)
    } else {
      return (nil, [])
    }

  case .individual(.exerciseTime), .individual(.bodyFat), .individual(.weight),
      .individual(.waistCircumference), .individual(.bodyMassIndex), .individual(.leanBodyMass):
    throw VitalHealthKitClientError.invalidRemappedResource
  }
}

func handleDistanceTimeseries(
  _ healthKitStore: HKHealthStore,
  _ vitalStorage: AnchorStorage,
  _ instruction: SyncInstruction,
  transform: ([LocalQuantitySample]) -> TimeSeriesData,
  options: ReadOptions
) async throws -> (ProcessedResourceData, [StoredAnchor]) {

  async let distanceWalkingRunning = handleActivityTimeseries(
    healthKitStore,
    vitalStorage,
    .distanceWalkingRunning,
    instruction,
    transform: TimeSeriesData.distance,
    options: options
  )

  async let distanceWheelchair = handleActivityTimeseries(
    healthKitStore,
    vitalStorage,
    .distanceWheelchair,
    instruction,
    transform: makeDistanceForWheelchairMode,
    options: options
  )

  let (samples0, anchor0) = try await distanceWalkingRunning
  let (samples1, anchor1) = try await distanceWheelchair

  guard
    case let .timeSeries(.distance(data0)) = samples0,
    case let .timeSeries(.distance(data1)) = samples1
  else {
    throw VitalHealthKitClientError.healthKitInvalidState(
      "distanceWalkingRunning and distanceWheelchair should have both returned .timeSeries(.distance(samples))"
    )
  }

  return (.timeSeries(.distance(data0 + data1)), anchor0 + anchor1)
}

private func makeDistanceForWheelchairMode(_ samples: [LocalQuantitySample]) -> TimeSeriesData {
  var samples = samples

  for offset in samples.indices {
    var metadata = (samples[offset].metadata ?? [:])
    metadata["wheelchair"] = "1"
    samples[offset].metadata = metadata
  }

  return .distance(samples)
}


func handleActivityTimeseries(
  _ healthKitStore: HKHealthStore,
  _ vitalStorage: AnchorStorage,
  _ id: HKQuantityTypeIdentifier,
  _ instruction: SyncInstruction,
  transform: ([LocalQuantitySample]) -> TimeSeriesData,
  options: ReadOptions
) async throws -> (ProcessedResourceData, [StoredAnchor]) {
  var anchors: [StoredAnchor] = []

  let (hourlyStats, statsAnchor) = try await queryHourlyStatistics(healthKitStore, vitalStorage, id, instruction)

  var samples = hourlyStats
  anchors.appendOptional(statsAnchor)

  if options.perDeviceActivityTS {
    let payload = try await handleTimeSeries(
      id,
      healthKitStore: healthKitStore,
      vitalStorage: vitalStorage,
      startDate: instruction.query.lowerBound,
      endDate: instruction.query.upperBound,
      options: options
    )
    samples += payload.samples
    anchors += payload.anchors
  }

  return (.timeSeries(transform(samples)), anchors)
}

func queryHourlyStatistics(
  _ store: HKHealthStore,
  _ anchorStorage: AnchorStorage,
  _ id: HKQuantityTypeIdentifier,
  _ instruction: SyncInstruction
) async throws -> ([LocalQuantitySample], StoredAnchor?) {

  // Round down earliest to the start of the whole hour
  // Round up latest to the next whole hour
  let earliest: Date

  let lastSynced = anchorStorage.read(key: "hourly-\(id.rawValue)")?.date ?? .distantPast

  switch instruction.stage {
  case .historical:
    earliest = instruction.query.lowerBound.beginningHour

  case .daily:
    // minimum of lastSynced or (upperBound - lookback),
    // but should not be earlier than lowerBound
    earliest = max(
      min(
        lastSynced,
        Date.dateAgo(instruction.query.upperBound, days: activityStatsDaysToLookback)
      ),
      instruction.query.lowerBound
    ).beginningHour
  }

  let latest: Date = instruction.query.upperBound.nextHour

  let type = HKQuantityType.quantityType(forIdentifier: id)!

  let statistics = try await StatisticsQueryDependencies.live(healthKitStore: store)
    .executeStatisticalQuery(type, earliest ..< latest, .hourly, nil)

  let unit = QuantityUnit(id)

  let samples = statistics.compactMap { value in
    return LocalQuantitySample(value, unit: unit)
  }
  let anchor = StoredAnchor(key: "hourly-\(id.rawValue)", anchor: nil, date: latest, vitalAnchors: nil)
  return (samples, anchor)
}

func handleCategoryTimeSeries(
  _ id: HKCategoryTypeIdentifier,
  healthKitStore: HKHealthStore,
  vitalStorage: AnchorStorage,
  startDate: Date,
  endDate: Date,
  options: ReadOptions
) async throws -> (samples: [LocalQuantitySample], anchors: [StoredAnchor]) {

  var anchors: [StoredAnchor] = []

  let payload = try await anchoredQuery(
    healthKitStore: healthKitStore,
    vitalStorage: vitalStorage,
    type: .categoryType(forIdentifier: id)!,
    sampleClass: HKCategorySample.self,
    unit: (),
    limit: options.queryChunkSizes.timeseries,
    startDate: startDate,
    endDate: endDate,
    transform: { sample, _ in LocalQuantitySample.fromCategorySample(sample: sample) }
  )

  anchors.appendOptional(payload.anchor)

  return (samples: payload.sample, anchors: anchors)
}

func handleMindfulSessions(
  healthKitStore: HKHealthStore,
  vitalStorage: AnchorStorage,
  startDate: Date,
  endDate: Date,
  options: ReadOptions
) async throws -> (samples: [LocalQuantitySample], anchors: [StoredAnchor]) {

  var anchors: [StoredAnchor] = []

  let payload = try await anchoredQuery(
    healthKitStore: healthKitStore,
    vitalStorage: vitalStorage,
    type: .categoryType(forIdentifier: .mindfulSession)!,
    sampleClass: HKCategorySample.self,
    unit: (),
    limit: options.queryChunkSizes.timeseries,
    startDate: startDate,
    endDate: endDate,
    transform: { sample, _ in LocalQuantitySample.fromMindfulSession(sample: sample) }
  )

  anchors.appendOptional(payload.anchor)

  return (samples: payload.sample, anchors: anchors)
}

func handleProfile(
  healthKitStore: HKHealthStore,
  vitalStorage: AnchorStorage
) async throws -> (profilePatch: ProfilePatch?, anchors: [StoredAnchor]) {

  let storageKey = "profile"

  let sex = try healthKitStore.biologicalSex().biologicalSex
  let biologicalSex = ProfilePatch.BiologicalSex(healthKitSex: sex)

  let dateOfBirth = try healthKitStore.patched_dateOfBirthComponents()
    .flatMap(vitalCalendar.date(from:))

  let payload: [LocalQuantitySample] = try await querySample(
    healthKitStore: healthKitStore,
    type: .quantityType(forIdentifier: .height)!,
    sampleClass: HKQuantitySample.self,
    unit: QuantityUnit(.height),
    limit: 1,
    ascending: false,
    transform: LocalQuantitySample.init
  )

  let height = payload.last.map { Int($0.value)}
  let wheelchairUse = (try? healthKitStore.wheelchairUse())?.wheelchairUse == .yes ? true : nil

  let profile: ProfilePatch = .init(
    biologicalSex: biologicalSex,
    dateOfBirth: dateOfBirth,
    height: height,
    timeZone: TimeZone.current.identifier,
    wheelchairUse: wheelchairUse
  )
  let id = profile.id

  let anchor = vitalStorage.read(key: storageKey)
  let storedId = anchor?.vitalAnchors?.first?.id

  guard let id = id, storedId != id else {
    return (profilePatch: nil, anchors: [])
  }

  return (
    profilePatch: profile,
    anchors: [.init(key: storageKey, anchor: nil, date: Date(), vitalAnchors: [.init(id: id)])]
  )
}

func handleBody(
  healthKitStore: HKHealthStore,
  vitalStorage: AnchorStorage,
  instruction: SyncInstruction,
  options: ReadOptions = ReadOptions()
) async throws -> (bodyPatch: BodyPatch?, anchors: [StoredAnchor]) {

  let deviceTimeZoneCalendar = GregorianCalendar(timeZone: options.timeZone ?? .current)

  let workingRange: ClosedRange<GregorianCalendar.FloatingDate>?
  let anchors: [StoredAnchor]
  if let snapshot = vitalStorage.historicalSnapshot {
    let windowStart = deviceTimeZoneCalendar.floatingDate(of: snapshot.windowStart)

    let windowEndDate: Date
    if snapshot.isRecent {
      windowEndDate = snapshot.windowEnd
    } else {
      windowEndDate = snapshot.windowEnd.addingTimeInterval(-0.001)
    }

    let windowEnd = deviceTimeZoneCalendar.floatingDate(of: windowEndDate)
    workingRange = windowStart ... windowEnd
    anchors = []
  } else {
    (workingRange, anchors) = try await calculateBodySummaryWorkingRangeUsingAnchoredQuery(
      healthKitStore: healthKitStore,
      vitalStorage: vitalStorage,
      instruction: instruction,
      in: deviceTimeZoneCalendar
    )
  }

  if let workingRange = workingRange {
    let patch = try await queryBodySummaries(
      healthKitStore: healthKitStore,
      start: workingRange.lowerBound,
      end: workingRange.upperBound,
      in: deviceTimeZoneCalendar
    )

    return (patch, anchors)
  } else {
    return (nil, anchors)
  }
}

func handleMeal(
  healthKitStore: HKHealthStore,
  vitalStorage: AnchorStorage,
  startDate: Date,
  endDate: Date
) async throws -> (mealPatch: MealPatch, anchors: [StoredAnchor]) {
    let types: Set<HKQuantityType> = [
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
      HKQuantityType.quantityType(forIdentifier: .dietarySelenium)!,
    ]

  let sampleGroups = try await queryMulti(
    healthKitStore: healthKitStore,
    types: types,
    startDate: startDate,
    endDate: endDate
  )

  let meals = splitGroupBySourceBundle(sampleGroups)
    .flatMap { (sourceBundle, groups) in
        [
          HealthKitNutritionRawData(
            sourceBundle: sourceBundle,
            energyTotal: groups[HKQuantityType.quantityType(forIdentifier: .dietaryEnergyConsumed)!]?.map{ nutrient in
              LocalQuantitySample(nutrient as! HKQuantitySample, unit: QuantityUnit(.dietaryEnergyConsumed))
            },
            carbohydrates: groups[HKQuantityType.quantityType(forIdentifier: .dietaryCarbohydrates)!]?.map{ nutrient in
              LocalQuantitySample(nutrient as! HKQuantitySample, unit: QuantityUnit(.dietaryCarbohydrates))
            },
            fiber: groups[HKQuantityType.quantityType(forIdentifier: .dietaryFiber)!]?.map { nutrient in
              LocalQuantitySample(nutrient as! HKQuantitySample, unit: QuantityUnit(.dietaryFiber))
            },
            sugar: groups[HKQuantityType.quantityType(forIdentifier: .dietarySugar)!]?.map { nutrient in
              LocalQuantitySample(nutrient as! HKQuantitySample, unit: QuantityUnit(.dietarySugar))
            },
            fatTotal: groups[HKQuantityType.quantityType(forIdentifier: .dietaryFatTotal)!]?.map { nutrient in
              LocalQuantitySample(nutrient as! HKQuantitySample, unit: QuantityUnit(.dietaryFatTotal))
            },
            fatMonounsaturated: groups[HKQuantityType.quantityType(forIdentifier: .dietaryFatMonounsaturated)!]?.map { nutrient in
              LocalQuantitySample(nutrient as! HKQuantitySample, unit: QuantityUnit(.dietaryFatMonounsaturated))
            },
            fatPolyunsaturated: groups[HKQuantityType.quantityType(forIdentifier: .dietaryFatPolyunsaturated)!]?.map { nutrient in
              LocalQuantitySample(nutrient as! HKQuantitySample, unit: QuantityUnit(.dietaryFatPolyunsaturated))
            },
            fatSaturated: groups[HKQuantityType.quantityType(forIdentifier: .dietaryFatSaturated)!]?.map { nutrient in
              LocalQuantitySample(nutrient as! HKQuantitySample, unit: QuantityUnit(.dietaryFatSaturated))
            },
            cholesterol: groups[HKQuantityType.quantityType(forIdentifier: .dietaryCholesterol)!]?.map { nutrient in
              LocalQuantitySample(nutrient as! HKQuantitySample, unit: QuantityUnit(.dietaryCholesterol))
            },
            protein: groups[HKQuantityType.quantityType(forIdentifier: .dietaryProtein)!]?.map { nutrient in
              LocalQuantitySample(nutrient as! HKQuantitySample, unit: QuantityUnit(.dietaryProtein))
            },
            vitaminA: groups[HKQuantityType.quantityType(forIdentifier: .dietaryVitaminA)!]?.map { nutrient in
              LocalQuantitySample(nutrient as! HKQuantitySample, unit: QuantityUnit(.dietaryVitaminA))
            },
            vitaminB1: groups[HKQuantityType.quantityType(forIdentifier: .dietaryThiamin)!]?.map { nutrient in
              LocalQuantitySample(nutrient as! HKQuantitySample, unit: QuantityUnit(.dietaryThiamin))
            },
            riboflavin: groups[HKQuantityType.quantityType(forIdentifier: .dietaryRiboflavin)!]?.map { nutrient in
              LocalQuantitySample(nutrient as! HKQuantitySample, unit: QuantityUnit(.dietaryRiboflavin))
            },
            niacin: groups[HKQuantityType.quantityType(forIdentifier: .dietaryNiacin)!]?.map { nutrient in
              LocalQuantitySample(nutrient as! HKQuantitySample, unit: QuantityUnit(.dietaryNiacin))
            },
            pantothenicAcid: groups[HKQuantityType.quantityType(forIdentifier: .dietaryPantothenicAcid)!]?.map { nutrient in
              LocalQuantitySample(nutrient as! HKQuantitySample, unit: QuantityUnit(.dietaryPantothenicAcid))
            },
            vitaminB6: groups[HKQuantityType.quantityType(forIdentifier: .dietaryVitaminB6)!]?.map { nutrient in
              LocalQuantitySample(nutrient as! HKQuantitySample, unit: QuantityUnit(.dietaryVitaminB6))
            },
            biotin: groups[HKQuantityType.quantityType(forIdentifier: .dietaryBiotin)!]?.map { nutrient in
              LocalQuantitySample(nutrient as! HKQuantitySample, unit: QuantityUnit(.dietaryBiotin))
            },
            vitaminB12: groups[HKQuantityType.quantityType(forIdentifier: .dietaryVitaminB12)!]?.map { nutrient in
              LocalQuantitySample(nutrient as! HKQuantitySample, unit: QuantityUnit(.dietaryVitaminB12))
            },
            vitaminC: groups[HKQuantityType.quantityType(forIdentifier: .dietaryVitaminC)!]?.map { nutrient in
              LocalQuantitySample(nutrient as! HKQuantitySample, unit: QuantityUnit(.dietaryVitaminC))
            },
            vitaminD: groups[HKQuantityType.quantityType(forIdentifier: .dietaryVitaminD)!]?.map { nutrient in
              LocalQuantitySample(nutrient as! HKQuantitySample, unit: QuantityUnit(.dietaryVitaminD))
            },
            vitaminE: groups[HKQuantityType.quantityType(forIdentifier: .dietaryVitaminE)!]?.map { nutrient in
              LocalQuantitySample(nutrient as! HKQuantitySample, unit: QuantityUnit(.dietaryVitaminE))
            },
            vitaminK: groups[HKQuantityType.quantityType(forIdentifier: .dietaryVitaminK)!]?.map { nutrient in
              LocalQuantitySample(nutrient as! HKQuantitySample, unit: QuantityUnit(.dietaryVitaminK))
            },
            folicAcid: groups[HKQuantityType.quantityType(forIdentifier: .dietaryFolate)!]?.map { nutrient in
              LocalQuantitySample(nutrient as! HKQuantitySample, unit: QuantityUnit(.dietaryFolate))
            },
            calcium: groups[HKQuantityType.quantityType(forIdentifier: .dietaryCalcium)!]?.map { nutrient in
              LocalQuantitySample(nutrient as! HKQuantitySample, unit: QuantityUnit(.dietaryCalcium))
            },
            chloride: groups[HKQuantityType.quantityType(forIdentifier: .dietaryChloride)!]?.map { nutrient in
              LocalQuantitySample(nutrient as! HKQuantitySample, unit: QuantityUnit(.dietaryChloride))
            },
            iron: groups[HKQuantityType.quantityType(forIdentifier: .dietaryIron)!]?.map { nutrient in
              LocalQuantitySample(nutrient as! HKQuantitySample, unit: QuantityUnit(.dietaryIron))
            },
            magnesium: groups[HKQuantityType.quantityType(forIdentifier: .dietaryMagnesium)!]?.map { nutrient in
              LocalQuantitySample(nutrient as! HKQuantitySample, unit: QuantityUnit(.dietaryMagnesium))
            },
            phosphorus: groups[HKQuantityType.quantityType(forIdentifier: .dietaryPhosphorus)!]?.map { nutrient in
              LocalQuantitySample(nutrient as! HKQuantitySample, unit: QuantityUnit(.dietaryPhosphorus))
            },
            potassium: groups[HKQuantityType.quantityType(forIdentifier: .dietaryPotassium)!]?.map { nutrient in
              LocalQuantitySample(nutrient as! HKQuantitySample, unit: QuantityUnit(.dietaryPotassium))
            },
            sodium: groups[HKQuantityType.quantityType(forIdentifier: .dietarySodium)!]?.map { nutrient in
              LocalQuantitySample(nutrient as! HKQuantitySample, unit: QuantityUnit(.dietarySodium))
            },
            zinc: groups[HKQuantityType.quantityType(forIdentifier: .dietaryZinc)!]?.map { nutrient in
              LocalQuantitySample(nutrient as! HKQuantitySample, unit: QuantityUnit(.dietaryZinc))
            },
            chromium: groups[HKQuantityType.quantityType(forIdentifier: .dietaryChromium)!]?.map { nutrient in
              LocalQuantitySample(nutrient as! HKQuantitySample, unit: QuantityUnit(.dietaryChromium))
            },
            copper: groups[HKQuantityType.quantityType(forIdentifier: .dietaryCopper)!]?.map { nutrient in
              LocalQuantitySample(nutrient as! HKQuantitySample, unit: QuantityUnit(.dietaryCopper))
            },
            iodine: groups[HKQuantityType.quantityType(forIdentifier: .dietaryIodine)!]?.map { nutrient in
              LocalQuantitySample(nutrient as! HKQuantitySample, unit: QuantityUnit(.dietaryIodine))
            },
            manganese: groups[HKQuantityType.quantityType(forIdentifier: .dietaryManganese)!]?.map { nutrient in
              LocalQuantitySample(nutrient as! HKQuantitySample, unit: QuantityUnit(.dietaryManganese))
            },
            molybdenum: groups[HKQuantityType.quantityType(forIdentifier: .dietaryMolybdenum)!]?.map { nutrient in
              LocalQuantitySample(nutrient as! HKQuantitySample, unit: QuantityUnit(.dietaryMolybdenum))
            },
            selenium: groups[HKQuantityType.quantityType(forIdentifier: .dietarySelenium)!]?.map { nutrient in
              LocalQuantitySample(nutrient as! HKQuantitySample, unit: QuantityUnit(.dietarySelenium))
            }
          )
        ]
    }

  let currentHash = try deterministicHash(for: meals)

  let previousAnchor = vitalStorage.read(key: "meals")
  let previousHash = previousAnchor?.vitalAnchors?.first?.id

  let newAnchors = [
    StoredAnchor(
      key: "meals",
      anchor: nil,
      date: Date(),
      vitalAnchors: [VitalAnchor(id: currentHash)]
    )
  ]

  VitalLogger.healthKit.info("hash: prev = \(previousHash ?? "nil"); curr = \(currentHash)", source: "Meals")

  if previousHash != currentHash {
    return (mealPatch: MealPatch(meals: meals.map{meal in ManualMealCreation(healthkit: meal)}), anchors: newAnchors)

  } else {
    return (mealPatch: MealPatch(meals: []), anchors: newAnchors)
  }
}

func handleSleep(
  healthKitStore: HKHealthStore,
  vitalStorage: AnchorStorage,
  startDate: Date,
  endDate: Date,
  options: ReadOptions
) async throws -> (sleepPatch: SleepPatch, anchors: [StoredAnchor]) {
  
  var anchors: [StoredAnchor] = []
  let sleepType = HKSampleType.categoryType(forIdentifier: .sleepAnalysis)!
  
  var predicate: NSPredicate?
  if #available(iOS 16.0, *) {
    predicate = HKCategoryValueSleepAnalysis.predicateForSamples(equalTo: [.asleepUnspecified, .asleepCore, .asleepREM, .asleepDeep, .awake, .inBed])
  }

  let payload = try await anchoredQuery(
    healthKitStore: healthKitStore,
    vitalStorage: vitalStorage,
    type: sleepType,
    sampleClass: HKCategorySample.self,
    unit: (),
    limit: options.queryChunkSizes.sleep,
    startDate: startDate,
    endDate: endDate,
    extraPredicate: predicate,
    transform: { sleep, _ in sleep }
  )

  anchors.appendOptional(payload.anchor)

  /// An iPhone is capable of recording sleep. We can see it by looking at the bundle identifier + productType.
  /// However we are only interested in sleep recorded with an Apple Watch.
  /// This filter discards iPhone recorded sleeps.
  ///
  ///
  /// NOTE: We are disabling  this for now. VIT-4156
  //  let sampleWithoutPhone = filterForWatch(samples: payload.sample)
  
  /// The goal of this filter is to remove sleep data generated by 3rd party apps that only do analyses.
  /// Apps like Pillow and SleepWatch are great, but we are only interested in data generated by devices (e.g. Apple Watch, Oura)
  let allowedSamples = filter(samples: payload.sample, by: options.sleepDataAllowlist)
  let seeds = allowedSamples.compactMap { $0 as? HKCategorySample }
  let seedIDs = Set(seeds.map(\.uuid))

  let admittedSamples: [HKCategorySample]
  if let bounds = options.sleepContextBounds {
    admittedSamples = try await completeSleepContext(
      seeds,
      healthKitStore: healthKitStore,
      bounds: bounds,
      predicate: predicate
    )
  } else {
    admittedSamples = seeds
  }

  /// Group the sleeps by source bundle before we try to stitch them into sleep sessions.
  let samplesByGroupKey = Dictionary(
    grouping: admittedSamples,
    by: {
      SleepGroupKey(
        bundleIdentifier: $0.sourceRevision.source.bundleIdentifier,
        productType: $0.sourceRevision.productType,
        metadata: sampleMetadataForSleepStitching($0)
      )
    }
  )

  var copies: [SleepPatch.Sleep] = []

  for (groupKey, sampleGroup) in samplesByGroupKey {
    let sourceRevision = sampleGroup[0].sourceRevision
    let device = sampleGroup[0].device
    var metadata = groupKey.metadata

    /// Sorting by start date is essential here, since HKAnchoredObjectQuery returns samples in insertion order.
    /// There is otherwise no guarantee of samples being somewhat chornologically ordered, and being so are important to
    /// achieve consistent and quality stitches across all sorts of HealthKit writers.
    var sleeps = sampleGroup.compactMap(SleepPatch.Sleep.init)
    sleeps.sort { $0.startDate < $1.startDate }

    /// Sleep samples can be sliced up. For example you can have a slice going from `2022-09-08 22:00` to `2022-09-08 22:15`
    /// And several others until the last one is `2022-09-09 07:00`. The goal of of `stitchedSleeps` is to put all these slices together
    /// Into a single `SleepPatch.Sleep` going from `2022-09-08 22:00` to `2022-09-08 22:15`
    let stitchedData = stitchedSleeps(sleeps: sleeps, sourceType: groupKey.sourceType)

    /// `stitchedSleeps` doesn't deal with non-consecutive samples. So it's possible to have a sequence of samples that belong to different
    /// providers (e.g. Apple Watch, Oura, Fitbit). The goal of `mergeSleeps` is to find overlapping sleeps that belong to the same provider and merge them
    let mergedData = mergeSleeps(sleeps: stitchedData)

    for var sleep in mergedData {
      // Skip sleeps that contain no seed sample from this query.
      if options.sleepContextBounds != nil {
        let containsSeed = sampleGroup.contains { sample in
          let isSeed = seedIDs.contains(sample.uuid)
          return isSeed
            && sample.startDate >= sleep.startDate
            && sample.endDate <= sleep.endDate
        }

        guard containsSeed else {
          continue
        }
      }

      // Older windows leave sleeps ending at or beyond the window end to the newer window.
      let endsInNewerWindow: Bool
      if
        let snapshot = vitalStorage.historicalSnapshot,
        !snapshot.isRecent
      {
        endsInNewerWindow = sleep.endDate >= snapshot.windowEnd
      } else {
        endsInNewerWindow = false
      }

      if endsInNewerWindow {
        continue
      }

      func fitSamples(
        sleep: inout SleepPatch.Sleep
      ) {
        for filteredSample in sampleGroup {
          if let categorySample = filteredSample as? HKCategorySample,
             let sleepAnalysis = HKCategoryValueSleepAnalysis(rawValue: categorySample.value),
             filteredSample.sourceRevision.productType == sleep.productType &&
              filteredSample.sourceRevision.source.bundleIdentifier == sleep.sourceBundle &&
              filteredSample.startDate >= sleep.startDate && filteredSample.endDate <= sleep.endDate

          {
            let sample = LocalQuantitySample(categorySample: categorySample)
            switch sleepAnalysis {
            case .asleepUnspecified:
              sleep.sleepStages.unspecifiedSleepSamples.append(sample)

            case .awake:
              sleep.sleepStages.awakeSleepSamples.append(sample)

            case .asleepCore:
              sleep.sleepStages.lightSleepSamples.append(sample)

            case .asleepREM:
              sleep.sleepStages.remSleepSamples.append(sample)

            case .asleepDeep:
              sleep.sleepStages.deepSleepSamples.append(sample)

            case .inBed:
              sleep.sleepStages.inBedSleepSamples.append(sample)

            @unknown default:
              sleep.sleepStages.unknownSleepSamples.append(sample)
            }
          }
        }
      }

      if #available(iOS 16.0, *) {
        fitSamples(sleep: &sleep)
      }

      var sampleMatching: NSPredicate

      if let device = device {
        // Same Device
        sampleMatching = HKQuery.predicateForObjects(from: [device])

      } else {

        // Apple does not tag sleep analysis samples with the HKDevice.
        // Let's try to grab the HKDevice through an associated sample.

        let samples = try await queryMulti(
          healthKitStore: healthKitStore,
          types: [
            .quantityType(forIdentifier: .heartRate)!,
            .quantityType(forIdentifier: .respiratoryRate)!,
            .quantityType(forIdentifier: .heartRateVariabilitySDNN)!,
          ],
          limit: 1,
          startDate: sleep.startDate,
          endDate: sleep.endDate,
          extraPredicates: Predicates([
            HKQuery.predicateForObjects(from: [sourceRevision.source])
          ]),
        )

        if let recoveredDevice = samples.lazy.flatMap({ $0.value }).compactMap({ $0.device }).first {

          sampleMatching = HKQuery.predicateForObjects(from: [recoveredDevice])

          // Override device metadata
          extractDeviceMetadata(from: recoveredDevice, into: &metadata)

        } else {

          // Same Source (not guaranteed to be same device)
          // This is the best we can do under HealthKit query predicate limitations.
          sampleMatching = HKQuery.predicateForObjects(from: [sourceRevision.source])

        }
      }

      let predicates = Predicates([sampleMatching])

      let wristTemperature: [LocalQuantitySample]

      if #available(iOS 16.0, *) {
        wristTemperature = try await querySample(
          healthKitStore: healthKitStore,
          type: .quantityType(forIdentifier: .appleSleepingWristTemperature)!,
          sampleClass: HKQuantitySample.self,
          unit: QuantityUnit(.appleSleepingWristTemperature),
          startDate: sleep.startDate,
          endDate: sleep.endDate,
          extraPredicates: predicates.wrapped,
          // `appleSleepingWristTemperature` sometimes falls outside the bounds of a sleep
          // This means that if we use `strictStartDate` we won't pick up these values.
          options: [],
          transform: LocalQuantitySample.init
        )

      } else {
        wristTemperature = []
      }

      let stats = StatisticsQueryDependencies.live(healthKitStore: healthKitStore)
      let queryInterval = sleep.startDate ..< sleep.endDate

      async let _heartRateStatistics = try stats.executeSingleStatisticsQuery(
        HKQuantityType.quantityType(forIdentifier: .heartRate)!,
        queryInterval,
        [.discreteMin, .discreteMax, .discreteAverage],
        predicates
      )

      async let _hrvStatistics = try await stats.executeSingleStatisticsQuery(
        HKQuantityType.quantityType(forIdentifier: .heartRateVariabilitySDNN)!,
        queryInterval,
        [.discreteAverage],
        predicates
      )

      async let _respiratoryRateStatistics = try await stats.executeSingleStatisticsQuery(
        HKQuantityType.quantityType(forIdentifier: .respiratoryRate)!,
        queryInterval,
        [.discreteAverage],
        predicates
      )

      var copy = sleep

      let heartRateStatistics = try await _heartRateStatistics
      let heartRateUnit = QuantityUnit(.heartRate).healthKitRepresentation
      copy.heartRateMean = (heartRateStatistics?.averageQuantity()?.doubleValue(for: heartRateUnit)).map(Int.init)
      copy.heartRateMinimum = (heartRateStatistics?.minimumQuantity()?.doubleValue(for: heartRateUnit)).map(Int.init)
      copy.heartRateMaximum = (heartRateStatistics?.maximumQuantity()?.doubleValue(for: heartRateUnit)).map(Int.init)

      let respiratoryRateStatistics = try await _respiratoryRateStatistics
      let respiratoryRateUnit = QuantityUnit(.respiratoryRate).healthKitRepresentation
      copy.respiratoryRateMean = respiratoryRateStatistics?.averageQuantity()?.doubleValue(for: respiratoryRateUnit)

      let hrvStatistics = try await _hrvStatistics
      let hrvUnit = QuantityUnit(.heartRateVariabilitySDNN).healthKitRepresentation
      copy.hrvMeanSdnn = hrvStatistics?.averageQuantity()?.doubleValue(for: hrvUnit)

      copy.wristTemperature = wristTemperature
      copy.metadata = metadata

      copies.append(copy)
    }
  }

  return (.init(sleep: copies), anchors)
}

func handleActivity(
  healthKitStore: HKHealthStore,
  vitalStorage: AnchorStorage,
  instruction: SyncInstruction,
  options: ReadOptions
) async throws -> (activityPatch: ActivityPatch?, anchors: [StoredAnchor]) {

  let dependencies = StatisticsQueryDependencies.live(
    healthKitStore: healthKitStore
  )

  let deviceTimeZoneCalendar = GregorianCalendar(timeZone: options.timeZone ?? .current)

  let daySummaries: [GregorianCalendar.FloatingDate: ActivityPatch.DaySummary]

  // The daily/historical stage query bound in full
  let proposedLowerBound = deviceTimeZoneCalendar.floatingDate(
    of: instruction.query.lowerBound
  )

  let upperBoundDate: Date
  if let snapshot = vitalStorage.historicalSnapshot {
    if snapshot.isRecent {
      upperBoundDate = snapshot.windowEnd
    } else {
      upperBoundDate = snapshot.windowEnd.addingTimeInterval(-0.001)
    }
  } else {
    upperBoundDate = instruction.query.upperBound
  }
  let proposedUpperBound = deviceTimeZoneCalendar.floatingDate(
    of: upperBoundDate
  )

  // lastSynced cannot exceed the proposedUpperBound (typically today)
  let lastSynced = min(
    GregorianCalendar.utc.floatingDate(
      of: vitalStorage.read(key: "activityDaySummary")?.date ?? .distantPast
    ),
    proposedUpperBound
  )

  // The query bound this iteration would work on:
  // - inclusive lower bound
  let workingLowerBound: GregorianCalendar.FloatingDate
  // - inclusive upper bound
  let workingUpperBound: GregorianCalendar.FloatingDate
  let hasMore: Bool

  switch instruction.stage {
  case .daily:
    // minimum of lastSynced or (upperBound - lookback),
    // but should not be earlier than lowerBound
    workingLowerBound = max(
      min(
        lastSynced,
        deviceTimeZoneCalendar.offset(proposedUpperBound, byDays: -activityStatsDaysToLookback)
      ),
      proposedLowerBound
    )
    workingUpperBound = proposedUpperBound
    hasMore = false

  case .historical:
    // instruction.query.lowerBound is frozen wrt LocalSyncState.historicalStageAnchor
    // instruction.query.upperBound however can change across iterations wrt `Date.now()`.
    workingLowerBound = max(
      lastSynced,
      proposedLowerBound
    )
    workingUpperBound = min(
      deviceTimeZoneCalendar.offset(workingLowerBound, byDays: 30),
      proposedUpperBound
    )

    // If workingUpperBound reaches proposedUpperBound, this iteration is the last 30-day period.
    hasMore = workingUpperBound < proposedUpperBound
  }

  daySummaries = try await queryActivityDaySummariesUsingUserTimeZoneHistory(
    dependencies: dependencies,
    start: workingLowerBound,
    end: workingUpperBound
  )

  let patch = activityPatchGroupedByDay(summaries: daySummaries, samples: ActivityPatch.Activity(), in: deviceTimeZoneCalendar)

  // [ Daily stage ]
  // `date` has no meaning.
  // [ Historical stage ]
  // `date` saves the exclusive upper bound of this iteration, a la the inclusive lower bound of
  // the next iteration.
  let nextLowerBound = deviceTimeZoneCalendar.offset(workingUpperBound, byDays: 1)
  let anchors = [
    StoredAnchor(
      key: "activityDaySummary",
      anchor: nil,
      date: GregorianCalendar.utc.startOfDay(nextLowerBound),
      vitalAnchors: nil,
      hasMore: hasMore
    )
  ]

  return (patch, anchors: anchors)
}

func handleWorkouts(
  healthKitStore: HKHealthStore,
  vitalStorage: AnchorStorage,
  startDate: Date,
  endDate: Date,
  options: ReadOptions
) async throws -> (workoutPatch: WorkoutPatch, anchors: [StoredAnchor]) {
  
  var anchors: [StoredAnchor] = []
  
  let payload: (sample: [HKWorkout], anchor: StoredAnchor?)  = try await anchoredQuery(
    healthKitStore: healthKitStore,
    vitalStorage: vitalStorage,
    type: .workoutType(),
    sampleClass: HKWorkout.self,
    unit: (),
    limit: options.queryChunkSizes.workout,
    startDate: startDate,
    endDate: endDate,
    transform: { workout, _ in workout }
  )
  
  if var anchor = payload.anchor {
    anchors.append(anchor)
  }

  let knownAge: Int?
  do {
    let dateOfBirth = try healthKitStore.patched_dateOfBirthComponents()
    knownAge = dateOfBirth.flatMap { dob in
      vitalCalendar.dateComponents(
        [.year],
        from: dob,
        to: vitalCalendar.dateComponents(in: .current, from: Date())
      ).year
    }
  } catch _ {
    knownAge = nil
  }
  let zoneMaxHr = Double(220 - (knownAge ?? 30))

  var copies: [WorkoutPatch.Workout] = []

  for workout in payload.sample {

    var patch = WorkoutPatch.Workout(workout)

    var sampleMatching = [NSPredicate]()

    // Samples directly associated with the workout
    sampleMatching.append(HKQuery.predicateForObjects(from: workout))

    if let device = workout.device {
      // OR Same Device
      sampleMatching.append(HKQuery.predicateForObjects(from: [device]))

    } else {

      // OR Same Source (not guaranteed to be the same device)
      // This is the best we can do given the HealthKit query predicate limitations.
      sampleMatching.append(
        HKQuery.predicateForObjects(from: [workout.sourceRevision.source])
      )
    }

    let queryInterval = workout.startDate ..< workout.endDate
    let predicates = Predicates([
      NSCompoundPredicate(orPredicateWithSubpredicates: sampleMatching)
    ])

    async let applyStatistics = options.workoutHeartRate
      ? computeHeartRateStatistics(in: queryInterval, predicates: predicates, zoneMaxHr: zoneMaxHr, knownAge: knownAge, workoutID: workout.uuid, in: healthKitStore)
      : nil
    (try await applyStatistics)?(&patch)

    copies.append(patch)
  }
  
  return (.init(workouts: copies), anchors)
}

func handleWorkoutStream(
  healthKitStore: HKHealthStore,
  vitalStorage: AnchorStorage,
  options: ReadOptions
) async throws -> (workoutStreamPatch: WorkoutStreamPatch?, anchors: [StoredAnchor]) {
  guard options.workoutStream else {
    return (nil, [])
  }

  let worklist = WorkoutStreamWorklistStore.shared
  let lane = options.workoutStreamLane
  let queue = await worklist.snapshot(lane: lane)
  guard queue.isEmpty == false else {
    return (nil, [])
  }

  let streamEntries = try await queryableWorkoutStreamTypes()
  guard streamEntries.isEmpty == false else {
    return (nil, [])
  }

  let planFingerprint = workoutStreamComponentPlanFingerprint(streamEntries)
  let stagingStore = WorkoutStreamStagingStore.shared
  await stagingStore.reconcile(anchorStorage: vitalStorage)
  let session = try await stagingStore.prepareWorklistSession(
    queue: queue,
    lane: lane,
    componentPlanFingerprint: planFingerprint
  )

  var attachments: [WorkoutStreamPatch.StreamAttachment] = []
  var completedWithoutUpload: [UUID] = []

  for item in queue {
    try Task.checkCancellation()

    try await stagingStore.appendWorkItem(session: session, workoutID: item.id)

    guard let workout = try await queryWorkout(healthKitStore, id: item.id) else {
      completedWithoutUpload.append(item.id)
      continue
    }

    let stream = try await computeWorkoutStream(
      for: workout,
      in: healthKitStore,
      session: session,
      entries: streamEntries,
      concurrencyLimit: options.workoutStreamConcurrency
    )

    guard stream.components.isEmpty == false else {
      completedWithoutUpload.append(item.id)
      continue
    }

    attachments.append(
      WorkoutStreamPatch.StreamAttachment(
        id: item.id,
        startDate: item.startDate,
        endDate: item.endDate,
        sourceBundle: item.sourceBundle,
        productType: item.productType,
        sport: item.sport,
        metadata: item.metadata,
        stream: stream
      )
    )

    if try await stagingStore.byteCount(session: session) >= workoutStreamFlushByteThreshold {
      break
    }
  }

  await worklist.remove(completedWithoutUpload, lane: lane)

  guard attachments.isEmpty == false else {
    await stagingStore.deleteSession(session)
    return (nil, [])
  }

  let attachmentIDs = Set(attachments.map(\.id))
  let remainingQueue = await worklist.snapshot(lane: lane)
  let hasMore = remainingQueue.contains { attachmentIDs.contains($0.id) == false }

  let anchor = StoredAnchor(
    key: "workout_stream_worklist",
    anchor: nil,
    date: nil,
    vitalAnchors: nil,
    hasMore: hasMore,
    artifactDirectory: session.artifactDirectory
  )

  return (WorkoutStreamPatch(workouts: attachments), [anchor])
}

func handleBloodPressure(
  healthKitStore: HKHealthStore,
  vitalStorage: AnchorStorage,
  startDate: Date,
  endDate: Date,
  options: ReadOptions
) async throws -> (bloodPressure: [LocalBloodPressureSample], anchors: [StoredAnchor]) {

  let bloodPressureIdentifier = HKCorrelationType.correlationType(forIdentifier: .bloodPressure)!
  
  let payload = try await anchoredQuery(
    healthKitStore: healthKitStore,
    vitalStorage: vitalStorage,
    type: bloodPressureIdentifier,
    sampleClass: HKCorrelation.self,
    unit: QuantityUnit(.bloodPressureSystolic),
    limit: options.queryChunkSizes.timeseries,
    startDate: startDate,
    endDate: endDate,
    transform: LocalBloodPressureSample.init
  )
  
  var anchors: [StoredAnchor] = []
  anchors.appendOptional(payload.anchor)
  
  return (bloodPressure: payload.sample, anchors: anchors)
}

func handleTimeSeries(
  _ id: HKQuantityTypeIdentifier,
  healthKitStore: HKHealthStore,
  vitalStorage: AnchorStorage,
  startDate: Date,
  endDate: Date,
  options: ReadOptions
) async throws -> (samples: [LocalQuantitySample], anchors: [StoredAnchor]) {
  
  let payload = try await anchoredQuery(
    healthKitStore: healthKitStore,
    vitalStorage: vitalStorage,
    type: .quantityType(forIdentifier: id)!,
    sampleClass: HKQuantitySample.self,
    unit: QuantityUnit(id),
    limit: options.queryChunkSizes.timeseries,
    startDate: startDate,
    endDate: endDate,
    transform: LocalQuantitySample.init
  )
  
  var anchors: [StoredAnchor] = []
  
  anchors.appendOptional(payload.anchor)
  
  return (payload.sample ,anchors)
}

func anchoredQuery<Sample: HKSample, Result, SampleUnit>(
  healthKitStore: HKHealthStore,
  vitalStorage: AnchorStorage,
  type: HKSampleType,
  sampleClass: Sample.Type,
  unit: SampleUnit,
  limit: Int,
  startDate: Date? = nil,
  endDate: Date? = nil,
  extraPredicate: NSPredicate? = nil,
  transform: @escaping (Sample, SampleUnit) -> Result?
) async throws -> (sample: [Result], anchor: StoredAnchor?) {

  let shortID = "Query,\(type.shortenedIdentifier)"

  VitalLogger.healthKit.info("batch begin with bound \(startDate?.description ?? "nil") ..< \(endDate?.description ?? "nil")", source: shortID)
  defer {
    VitalLogger.healthKit.info("batch ended", source: shortID)
  }

  var samplesToReturn: [[Result]] = []
  var latestAnchor: StoredAnchor? = nil
  var tally = 0
  var attemptsRemaining = 4

  // AnchoredQuery returns both new & deleted objects, which means new could stay below the limit
  // sometimes.
  //
  // Try to fill up to the target batch size, with at most 4 attempts.
  repeat {

    let (samples, anchor) = try await anchoredQueryCore(
      healthKitStore,
      vitalStorage: AnchorStorageOverlay(
        wrapped: vitalStorage,
        uncommittedAnchors: latestAnchor.map { [$0] } ?? []
      ),
      type: type,
      sampleClass: sampleClass,
      unit: unit,
      limit: limit - tally,
      startDate: startDate,
      endDate: endDate,
      extraPredicate: extraPredicate,
      transform: transform
    )

    tally += samples.count
    samplesToReturn.append(samples)
    latestAnchor = anchor
    attemptsRemaining -= 1

  } while (latestAnchor?.hasMore ?? false) && tally < limit && attemptsRemaining > 0

  return (samplesToReturn.flatMap { $0 }, latestAnchor)
}

private func anchoredQueryCore<Sample: HKSample, Result, SampleUnit>(
  _ healthKitStore: HKHealthStore,
  vitalStorage: AnchorStorage,
  type: HKSampleType,
  sampleClass: Sample.Type,
  unit: SampleUnit,
  limit: Int,
  startDate: Date?,
  endDate: Date?,
  extraPredicate: NSPredicate?,
  transform: @escaping (Sample, SampleUnit) -> Result?
) async throws -> (sample: [Result], anchor: StoredAnchor?) {

  if let snapshot = vitalStorage.historicalSnapshot {
    return try await historicalSampleQuery(
      healthKitStore: healthKitStore,
      vitalStorage: vitalStorage,
      snapshot: snapshot,
      type: type,
      sampleClass: sampleClass,
      unit: unit,
      limit: limit,
      startDate: startDate,
      endDate: endDate,
      extraPredicate: extraPredicate,
      transform: transform
    )
  }

  let signpost = VitalLogger.Signpost.begin(name: "anchoredQuery", description: type.shortenedIdentifier)
  defer { signpost.end() }

  let shortID = "Query,\(type.shortenedIdentifier)"

  let handle = CancellableQueryHandle<(sample: [Result], anchor: StoredAnchor?)> { continuation in
    let currentAnchor = vitalStorage.read(key: String(describing: type.self))?.anchor

    let handler: AnchorQueryHandler = { (query, samples, deletedObject, newAnchor, error) in
      VitalLogger.healthKit.info("anchor[out]: \((newAnchor?.description ?? "nil").dropFirst(16).prefix(16))", source: shortID)

      if let error = error {
        handleHealthKitError(
          error: error,
          noDataRepresentation: {
            let storedAnchor = StoredAnchor(
              key: String(describing: type),
              anchor: newAnchor,
              date: Date(),
              vitalAnchors: nil
            )
            return ([], storedAnchor)
          },
          continuation: continuation,
          source: shortID
        )
        return
      }

      let samples = samples ?? []
      let deletedObject = deletedObject ?? []

      let anchorToStore = StoredAnchor(
        key: String(describing: type),
        anchor: newAnchor,
        date: Date(),
        vitalAnchors: nil,
        // We cannot rely on samples.count because:
        // 1. the limit is dynamically shared by samples & deletedObject
        // 2. HealthKit does not guarantee samples.count + deletedObject.count == limit
        // So the only reliable indicator is anchor equality.
        hasMore: currentAnchor != newAnchor
      )

      VitalLogger.healthKit.info("found \(samples.count) new, \(deletedObject.count) deleted, \(anchorToStore.hasMore ? "hasMore" : "noMore")", source: shortID)

      var results = [Result]()
      results.reserveCapacity(samples.count)

      for sample in samples {
        if let result = transform(unsafeDowncast(sample, to: Sample.self), unit) {
          results.append(result)
        }
      }

      continuation.resume(with: .success((results, anchorToStore)))
    }
    
    var predicate = HKQuery.predicateForSamples(withStart: startDate, end: endDate, options: [])
    
    if let extraPredicate = extraPredicate {
      predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [predicate, extraPredicate])
    }

    let query = HKAnchoredObjectQuery(
      type: type,
      predicate: predicate,
      anchor: currentAnchor,
      limit: limit > 0 ? limit : HKObjectQueryNoLimit,
      resultsHandler: handler
    )

    VitalLogger.healthKit.info("anchor[in]: \((currentAnchor?.description ?? "nil").dropFirst(16).prefix(16))", source: shortID)

    return query
  }

  return try await handle.execute(in: healthKitStore)
}

@HealthKitActor
func queryMulti(
  healthKitStore: HKHealthStore,
  types: Set<HKSampleType>,
  limit: Int = 0,
  startDate: Date? = nil,
  endDate: Date? = nil,
  extraPredicates: Predicates = Predicates([])
) async throws -> [HKSampleType: [HKSample]] {
  guard #available(iOS 15.0, *) else {
    return try await withThrowingTaskGroup(of: (key: HKSampleType, samples: [HKSample]).self) { group in
      for type in types {
        group.addTask { @HealthKitActor in
          let samples = try await querySingle(
            healthKitStore,
            type: type,
            limit: limit,
            startDate: startDate,
            endDate: endDate,
            extraPredicates: extraPredicates
          )

          return (type, samples)
        }
      }

      return try await group.reduce(into: [:]) { result, entry in
        result[entry.key] = entry.samples
      }
    }
  }

  let shortIDs = types.map(\.shortenedIdentifier).joined(separator: ",")
  let logId = "queryMulti,\(shortIDs)"
  let signpost = VitalLogger.Signpost.begin(name: "queryMulti", description: shortIDs)
  defer { signpost.end() }

  // iOS 15+: Single query to match multiple HKSampleTypes

  // Need to pre-filter the types
  let typeStatuses = try await VitalHealthKitStore.live.authorizationStateForHealthKitTypes(types)
  let queryableTypes = typeStatuses.compactMap { (type, status) in status != .notDetermined ? type : nil }
  VitalLogger.healthKit.info("\(types.count) requested; \(queryableTypes.count) queryable", source: logId)

  // If there is no queryable types, quit early.
  // HKSampleQuery does not like an empty array of queryDescriptors.
  guard !queryableTypes.isEmpty else {
    return [:]
  }
  
  let handle = CancellableQueryHandle<[HKSampleType: [HKSample]]> { continuation in

    let handler: (HKSampleQuery, [HKSample]?, Error?) -> Void = { (query, samples, error) in

      if let error = error {
        handleHealthKitError(error: error, noDataRepresentation: { [:] }, continuation: continuation, source: logId)
        return
      }

      let samples = Dictionary.init(grouping: samples ?? [], by: \.sampleType)
      continuation.resume(with: .success(samples))
    }

    var predicate = HKQuery.predicateForSamples(withStart: startDate, end: endDate, options: [])

    if !extraPredicates.wrapped.isEmpty {
      predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [predicate] + extraPredicates.wrapped)
    }

    let query = HKSampleQuery(
      queryDescriptors: queryableTypes.map { type in
        HKQueryDescriptor(sampleType: type as! HKSampleType, predicate: predicate)
      },
      limit: limit > 0 ? limit * types.count : HKObjectQueryNoLimit,
      sortDescriptors: [NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: true)],
      resultsHandler: handler
    )

    return query
  }

  return try await handle.execute(in: healthKitStore)
}

@HealthKitActor
func querySingle(
  _ healthKitStore: HKHealthStore,
  type: HKSampleType,
  limit: Int = 0,
  startDate: Date? = nil,
  endDate: Date? = nil,
  extraPredicates: Predicates = Predicates([])
) async throws -> [HKSample] {

  let shortID = type.shortenedIdentifier
  let signpost = VitalLogger.Signpost.begin(name: "querySingle", description: shortID)
  defer { signpost.end() }

  let handle = CancellableQueryHandle<[HKSample]> { continuation in
    let handler: (HKSampleQuery, [HKSample]?, Error?) -> Void = { (query, samples, error) in

      if let error = error {
        handleHealthKitError(error: error, noDataRepresentation: { [] }, continuation: continuation, source: "querySingle,\(shortID)")
        return
      }

      continuation.resume(with: .success(samples ?? []))
    }

    var predicate = HKQuery.predicateForSamples(withStart: startDate, end: endDate, options: [])

    if !extraPredicates.wrapped.isEmpty {
      predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [predicate] + extraPredicates.wrapped)
    }

    let query = HKSampleQuery(
      sampleType: type,
      predicate: predicate,
      limit: limit > 0 ? limit : HKObjectQueryNoLimit,
      sortDescriptors: [NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: true)],
      resultsHandler: handler
    )

    return query
  }

  return try await handle.execute(in: healthKitStore)
}


func calculateIdsForAnchorsPopulation(
  vitalStatistics: [VitalStatistics],
  date: Date
) -> [VitalAnchor] {
  let cleanedStatistics = vitalStatistics.filter { statistic in
    isValidStatistic(statistic)
  }
  
  /// Generate new anchors based on the read statistics values
  let newAnchors = cleanedStatistics.compactMap { statistics in
    generateIdForAnchor(statistics).map(VitalAnchor.init(id:))
  }
  
  let value = Set(newAnchors)
  return Array(value)
}

func calculateIdsForAnchorsAndData(
  vitalStatistics: [VitalStatistics],
  existingAnchors: [VitalAnchor],
  key: String,
  date: Date
) -> ([VitalStatistics], StoredAnchor) {
  
  /// Clean-up the values with zero
  let cleanedStatistics = vitalStatistics.filter { statistic in
    isValidStatistic(statistic)
  }
  
  /// Generate new anchors based on the read statistics values
  let newAnchors = cleanedStatistics.compactMap { statistics in
    generateIdForAnchor(statistics).map(VitalAnchor.init(id:))
  }
    
  /// There's a difference between what we want to send to the server, versus what we want to store
  /// The ones to send, is the delta between the new versus the existing.
  let toSendIds = anchorsToSend(old: existingAnchors, new: newAnchors)
  
  /// The ones we want store is a union of all ids.
  let toStoreIds = anchorsToStore(old: existingAnchors, new: newAnchors)
  
  /// We can now filter the statistics that match the ids we want to send
  let dataToSend: [VitalStatistics] = cleanedStatistics.filter { statistics in
    guard let id = generateIdForAnchor(statistics) else {
      return false
    }
    
    return toSendIds.map(\.id).contains(id)
  }
  
  let storedAnchor = StoredAnchor(
    key: key,
    anchor: nil,
    date: date,
    vitalAnchors: toStoreIds
  )

  return (dataToSend, storedAnchor)
}


/// TODO: To be Removed
private func populateAnchorsForStatisticalQuery(
  dependency: StatisticsQueryDependencies,
  type: HKQuantityType,
  statisticsQueryStartDate: Date
) async throws -> [VitalAnchor] {
    
  let startDate = vitalCalendar.date(byAdding: .day, value: -21, to: statisticsQueryStartDate)!.dayStart
  let endDate = statisticsQueryStartDate.beginningHour

  let statistics = try await dependency.executeStatisticalQuery(type, startDate ..< endDate, .hourly, nil)
  let newAnchors = calculateIdsForAnchorsPopulation(
    vitalStatistics: statistics,
    date: endDate
  )

  return newAnchors
}

func queryActivityDaySummariesUsingUserTimeZoneHistory(
  dependencies: StatisticsQueryDependencies,
  start: GregorianCalendar.FloatingDate,
  end: GregorianCalendar.FloatingDate
) async throws -> [GregorianCalendar.FloatingDate: ActivityPatch.DaySummary] {
  let resolver = UserHistoryStore.shared.resolver()
  let startTimeZone = resolver.timeZone(for: start)
  let endTimeZone = resolver.timeZone(for: end)

  let deviceCurrentCalendar = GregorianCalendar(timeZone: endTimeZone)

  if startTimeZone == endTimeZone {
    // Fast path
    return try await queryActivityDaySummaries(
      dependencies: dependencies,
      start: start,
      end: end,
      in: deviceCurrentCalendar
    )
  }

  // Slow path; query each day individually
  return try await withThrowingTaskGroup(of: [GregorianCalendar.FloatingDate: ActivityPatch.DaySummary].self) { group in
    for day in deviceCurrentCalendar.enumerate(start ... end) {
      group.addTask {
        try await queryActivityDaySummaries(
          dependencies: dependencies,
          start: day,
          end: day,
          in: GregorianCalendar(timeZone: resolver.timeZone(for: day))
        )
      }
    }

    return try await group.reduce(into: [:]) { accumulator, result in
      accumulator.merge(result, uniquingKeysWith: { lhs, rhs in rhs })
    }
  }
}

/// We compute one summary per quantity type for the calendar day in the
/// **CURRENT DEVICE TIME ZONE**. After all, a (floating) day cannot be
/// projected into UTC time without a time zone, and the user intuition is
/// to see numbers and time that align to their perception of time.
///
/// (where the device time zone is the closest approximation)
///
/// This is different from the typical hourly timeseries samples gathering process, which
/// works with `HKStatisticalCollectionQuery` solely in UTC time (`vitalCalendar`).
/// Hour granularity is time zone agnostic, and the resulting hourly samples can be reinterpreted into all
/// time zones pretty easily and consistently.
func queryActivityDaySummaries(
  dependencies: StatisticsQueryDependencies,
  start: GregorianCalendar.FloatingDate,
  end: GregorianCalendar.FloatingDate,
  in calendar: GregorianCalendar
) async throws -> [GregorianCalendar.FloatingDate: ActivityPatch.DaySummary] {
  // System wall time can go backwards. Cap the start time just in case.
  let datesToCompute = start ... end
  let queryInterval = calendar.timeRange(of: datesToCompute)

  VitalLogger.healthKit.info("lastComputed = \(start) now = \(end)", source: "DaySummary")
  VitalLogger.healthKit.info("recomputing \(queryInterval.lowerBound) ..< \(queryInterval.upperBound)", source: "DaySummary")

  async let _activeEnergyBurnedSum = dependencies.executeStatisticalQuery(
    HKQuantityType.quantityType(forIdentifier: .activeEnergyBurned)!,
    queryInterval,
    .daily,
    nil
  )
  async let _basalEnergyBurnedSum = dependencies.executeStatisticalQuery(
    HKQuantityType.quantityType(forIdentifier: .basalEnergyBurned)!,
    queryInterval,
    .daily,
    nil
  )
  async let _stepsSum = dependencies.executeStatisticalQuery(
    HKQuantityType.quantityType(forIdentifier: .stepCount)!,
    queryInterval,
    .daily,
    nil
  )
  async let _floorsClimbedSum = dependencies.executeStatisticalQuery(
    HKQuantityType.quantityType(forIdentifier: .flightsClimbed)!,
    queryInterval,
    .daily,
    nil
  )
  async let _distanceWalkingRunningSum = dependencies.executeStatisticalQuery(
    HKQuantityType.quantityType(forIdentifier: .distanceWalkingRunning)!,
    queryInterval,
    .daily,
    nil
  )
  async let _distanceWheelchair = dependencies.executeStatisticalQuery(
    HKQuantityType.quantityType(forIdentifier: .distanceWheelchair)!,
    queryInterval,
    .daily,
    nil
  )
  async let _pushCount = dependencies.executeStatisticalQuery(
    HKQuantityType.quantityType(forIdentifier: .pushCount)!,
    queryInterval,
    .daily,
    nil
  )
  async let _maxHeartRate = dependencies.executeStatisticalQuery(
    HKQuantityType.quantityType(forIdentifier: .heartRate)!,
    queryInterval,
    .daily,
    .discreteMax
  )

  async let _minHeartRate = dependencies.executeStatisticalQuery(
    HKQuantityType.quantityType(forIdentifier: .heartRate)!,
    queryInterval,
    .daily,
    .discreteMin
  )

  async let _averageHeartRate = dependencies.executeStatisticalQuery(
    HKQuantityType.quantityType(forIdentifier: .heartRate)!,
    queryInterval,
    .daily,
    .discreteAverage
  )

  async let _restingHeartRate = dependencies.executeStatisticalQuery(
    HKQuantityType.quantityType(forIdentifier: .restingHeartRate)!,
    queryInterval,
    .daily,
    nil
  )

  async let _appleExerciseTime = dependencies.executeStatisticalQuery(
    HKQuantityType.quantityType(forIdentifier: .appleExerciseTime)!,
    queryInterval,
    .daily,
    nil
  )

  func keyedByDate(_ statistics: [VitalStatistics]) -> [GregorianCalendar.FloatingDate: VitalStatistics] {
    Dictionary(grouping: statistics) {
      calendar.floatingDate(
        // Use midpoint to determine calendar date to avoid DST votality around `startDate` and `endDate`.
        of: $0.startDate.addingTimeInterval(
          $0.endDate.timeIntervalSince($0.startDate) * 0.5
        )
      )
    }
    .mapValues { statistics in
      assert(statistics.count == 1, "Expected statistical query to produce one stat per day. Found multiple stats per day.")
      return statistics[0]
    }
  }

  let activeEnergyBurnedSum = keyedByDate(try await _activeEnergyBurnedSum)
  let basalEnergyBurnedSum = keyedByDate(try await _basalEnergyBurnedSum)
  let stepsSum = keyedByDate(try await _stepsSum)
  let floorsClimbedSum = keyedByDate(try await _floorsClimbedSum)
  let distanceWalkingRunningSum = keyedByDate(try await _distanceWalkingRunningSum)
  let maxHeartRate = keyedByDate(try await _maxHeartRate)
  let minHeartRate = keyedByDate(try await _minHeartRate)
  let averageHeartRate = keyedByDate(try await _averageHeartRate)
  let restingHeartRate = keyedByDate(try await _restingHeartRate)
  
  let appleExerciseTime = keyedByDate(try await _appleExerciseTime)
  let distanceWheelchair = keyedByDate(try await _distanceWheelchair)
  let pushCount = keyedByDate(try await _pushCount)

  let resolver = UserHistoryStore.shared.resolver()

  var result = [GregorianCalendar.FloatingDate: ActivityPatch.DaySummary]()
  for date in calendar.enumerate(datesToCompute) {
    // Round down all sums to match Apple Health app behaviour.
    result[date] = ActivityPatch.DaySummary(
      calendarDate: date,
      activeEnergyBurnedSum: activeEnergyBurnedSum[date]?.value.rounded(.down),
      basalEnergyBurnedSum: basalEnergyBurnedSum[date]?.value.rounded(.down),
      stepsSum: (stepsSum[date]?.value.rounded(.down)).map(Int.init),
      floorsClimbedSum: (floorsClimbedSum[date]?.value.rounded(.down)).map(Int.init),
      distanceWalkingRunningSum: distanceWalkingRunningSum[date]?.value.rounded(.down),
      maxHeartRate: (maxHeartRate[date]?.value.rounded(.down)).map(Int.init),
      minHeartRate: (minHeartRate[date]?.value.rounded(.down)).map(Int.init),
      avgHeartRate: (averageHeartRate[date]?.value.rounded(.down)).map(Int.init),
      restingHeartRate: (restingHeartRate[date]?.value.rounded(.down)).map(Int.init),
      exerciseTime: (appleExerciseTime[date]?.value.rounded(.down)).map(Int.init),
      distanceWheelchair: (distanceWheelchair[date]?.value.rounded(.down)),
      wheelchairUse: resolver.wheelchairUse(for: date),
      wheelchairPush: (pushCount[date]?.value.rounded(.down)).map(Int.init)
    )
  }

  return result
}

func querySample<Sample: HKSample, SampleUnit, Result>(
  healthKitStore: HKHealthStore,
  type: HKSampleType,
  sampleClass: Sample.Type,
  unit: SampleUnit,
  limit: Int = 0,
  startDate: Date? = nil,
  endDate: Date? = nil,
  ascending: Bool = true,
  extraPredicates: [NSPredicate] = [],
  options: HKQueryOptions = [.strictStartDate],
  transform: @escaping (Sample, SampleUnit) -> Result?
) async throws -> [Result] {

  let shortID = "QuerySample,\(type.shortenedIdentifier)"

  let handle = CancellableQueryHandle<[Result]> { continuation in

    let handler: SampleQueryHandler = { (query, samples, error) in

      if let error = error {
        handleHealthKitError(error: error, noDataRepresentation: { [] }, continuation: continuation, source: shortID)
        return
      }

      let samples = samples ?? []
      var results: [Result] = []
      results.reserveCapacity(samples.count)

      for sample in samples {
        let sample = unsafeDowncast(sample, to: Sample.self)

        if let result = transform(sample, unit) {
          results.append(result)
        }
      }

      continuation.resume(returning: results)
    }
    
    var predicate = HKQuery.predicateForSamples(
      withStart: startDate,
      end: endDate,
      options: options
    )

    if !extraPredicates.isEmpty {
      predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [predicate] + extraPredicates)
    }

    let sort = [
      NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: ascending)
    ]

    let query = HKSampleQuery(
      sampleType: type,
      predicate: predicate,
      limit: limit > 0 ? limit : HKObjectQueryNoLimit,
      sortDescriptors: sort,
      resultsHandler: handler
    )
    
    return query
  }

  return try await handle.execute(in: healthKitStore)
}

func mergeSleeps(sleeps: [SleepPatch.Sleep]) -> [SleepPatch.Sleep] {
  
  func compareSleep(
    sleeps: [SleepPatch.Sleep],
    sleep: SleepPatch.Sleep
  ) -> [SleepPatch.Sleep] {
    
    for (index, value) in sleeps.enumerated() {
      
      if
        (value.startDate ... value.endDate).overlaps(sleep.startDate ... sleep.endDate) &&
          value.sourceBundle == sleep.sourceBundle
      {
        
        var copySleep = sleep
        copySleep.startDate = min(value.startDate, copySleep.startDate)
        copySleep.endDate = max(value.endDate, copySleep.endDate)
        
        var copySleeps = sleeps
        copySleeps.remove(at: index)
        
        return compareSleep(sleeps: copySleeps, sleep: copySleep)
      }
    }
    
    return sleeps + [sleep]
  }
  
  let sanityCheck = sleeps.filter {
    $0.endDate >= $0.startDate
  }
  
  return sanityCheck.reduce(into: []) { acc, sleep in
    acc = compareSleep(sleeps: acc, sleep: sleep)
  }
}

func stitchedSleeps(sleeps: [SleepPatch.Sleep], sourceType: SourceType) -> [SleepPatch.Sleep] {
  let allowedGapInMinutes = sleepStitchingGap(sourceType: sourceType) / 60

  return sleeps.reduce(into: []) { acc, newSleep in
    
    guard var lastValue = acc.last else {
      acc = [newSleep]
      return
    }
    
    guard lastValue.sourceBundle == newSleep.sourceBundle else {
      acc = acc + [newSleep]
      return
    }
    
    /// A) `newSleep` happens after `lastValue`
    ///
    /// |____________|   <->  |____________|
    ///    lastValue     X min     newSleep
    if newSleep.startDate > lastValue.endDate  {
      
      /// It happens in less than X minutes
      if isDuration(lastValue.endDate, newSleep.startDate, longerThan: allowedGapInMinutes * 60) == false {
        let newAcc = acc.dropLast()
        lastValue.endDate = newSleep.endDate
        acc = newAcc + [lastValue]
        return
      }
    }
    
    /// B) `lastValue` happens after `newSleep`
    ///
    /// |____________|  <->  |____________|
    ///    newSleep     X min     lastValue
    if lastValue.startDate > newSleep.endDate  {
      let longerThanAllowed = isDuration(newSleep.endDate, lastValue.startDate, longerThan: allowedGapInMinutes * 60)
      
      /// It happens in less than X minutes
      if longerThanAllowed == false {
        let newAcc = acc.dropLast()
        lastValue.startDate = newSleep.startDate
        acc = newAcc + [lastValue]
        return
      }
    }
    
    /// C) `lastValue` overlaps `newSleep` (and vice-versa)
    ///
    /// |____________|
    ///    newSleep
    ///       |____________|
    ///         lastValue
    
    if (lastValue.startDate ... lastValue.endDate).overlaps(newSleep.startDate ... newSleep.endDate) {
      let newAcc = acc.dropLast()
      
      lastValue.startDate = min(lastValue.startDate, newSleep.startDate)
      lastValue.endDate = max(lastValue.endDate, newSleep.endDate)
      
      acc = newAcc + [lastValue]
      return
    }
    
    /// There's no overlap, or the difference is more than 30 minutes.
    /// It's likely a completely new entry
    acc = acc + [newSleep]
  }
}

private func filterForWatch(samples: [HKSample]) -> [HKSample] {
  return samples.filter { sample in
    let bundleIdentifier = sample.sourceRevision.source.bundleIdentifier
    
    if bundleIdentifier.contains(AppIdentifier.appleHealthKit.rawValue) {

      /// Data generated from a watch can look like this `Optional("Watch4,4")`
      if let productType = sample.sourceRevision.productType {
        return productType.lowercased().contains("watch")
      } else {
        /// We don't know what this is.
        return false
      }
      
    } else {
      /// This sample was made by something else besides com.apple.healthkit
      /// So we allow it
      return true
    }
  }
}

private func filter(samples: some Sequence<HKSample>, by allowlist: AppAllowlist) -> [HKSample] {

  return samples.filter { sample in
    let bundleIdentifier = sample.sourceRevision.source.bundleIdentifier

    if
      let wasUserEntered = sample.metadata?[HKMetadataKeyWasUserEntered] as? Bool,
      wasUserEntered == true {
      /// If it's manually entered, allow the sample
      return true
    }

    // It wasn't user entered, so let's match it against the allowed bundle identifiers
    switch allowlist {
    case .all:
      return true

    case let .specific(appIds):
      for appId in appIds {
        if bundleIdentifier.contains(appId.rawValue) {
          return true
        }
      }
    }

    return false
  }
}

private func filter(samples: [HKSample], on productType: String, sourceBundle: String) -> [HKSample] {
  return samples.filter { sample in
    return sample.sourceRevision.productType == productType &&
    sample.sourceRevision.source.bundleIdentifier == sourceBundle
  }
}

private func isDuration(_ date1: Date, _ date2: Date, longerThan seconds: TimeInterval) -> Bool {
  let diff = abs(date1.timeIntervalSinceReferenceDate - date2.timeIntervalSinceReferenceDate)
  return diff > seconds
}

private func orderByDate(_ values: [LocalQuantitySample]) -> [LocalQuantitySample] {
  return values.sorted { $0.startDate < $1.startDate }
}

func activityPatchGroupedByDay(
  summaries: [GregorianCalendar.FloatingDate: ActivityPatch.DaySummary],
  samples: ActivityPatch.Activity,
  in calendar: GregorianCalendar
) -> ActivityPatch? {
  func grouped(_ samples: [LocalQuantitySample]) -> [GregorianCalendar.FloatingDate: [LocalQuantitySample]] {
    Dictionary(
     grouping: samples, by: { calendar.floatingDate(of: $0.startDate) }
   )
  }

  let activeEnergyBurned = grouped(samples.activeEnergyBurned)
  let basalEnergyBurned = grouped(samples.basalEnergyBurned)
  let steps = grouped(samples.steps)
  let distanceWalkingRunning = grouped(samples.distanceWalkingRunning)
  let floorsClimbed = grouped(samples.floorsClimbed)
  let vo2Max = grouped(samples.vo2Max)

  // Current assumption: Day summaries must have been computed from the earliest calendar date
  // touched by the samples we've loaded. So `summaries.key` must contain all the dates that have
  // data.
  let activities = summaries
    .filter { $0.value.isNotEmpty }
    .sorted(by: { $0.key < $1.key })
    .map { date, summary in
      ActivityPatch.Activity(
        daySummary: summary,
        activeEnergyBurned: activeEnergyBurned[date] ?? [],
        basalEnergyBurned: basalEnergyBurned[date] ?? [],
        steps: steps[date] ?? [],
        floorsClimbed: floorsClimbed[date] ?? [],
        distanceWalkingRunning: distanceWalkingRunning[date] ?? [],
        vo2Max: vo2Max[date] ?? []
      )
    }

  let patch = ActivityPatch(activities: activities)
  return patch.isNotEmpty ? patch : nil
}

struct SleepGroupKey: Hashable {
  let bundleIdentifier: String
  let productType: String?
  let metadata: [String: String]

  var sourceType: SourceType {
    return .infer(sourceBundle: bundleIdentifier, productType: productType)
  }
}
