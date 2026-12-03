import HealthKit
@_spi(VitalSDKInternals) import VitalCore

func historicalSampleQuery<Sample: HKSample, Result, SampleUnit>(
  healthKitStore: HKHealthStore,
  vitalStorage: AnchorStorage,
  snapshot: HistoricalBackfill,
  type: HKSampleType,
  sampleClass: Sample.Type,
  unit: SampleUnit,
  limit: Int,
  startDate: Date?,
  endDate: Date?,
  extraPredicate: NSPredicate?,
  transform: @escaping (Sample, SampleUnit) -> Result?
) async throws -> (sample: [Result], anchor: StoredAnchor?) {
  let key = type.identifier
  let checkpoint = vitalStorage.read(key: key)

  var predicates: [NSPredicate] = []
  if let extraPredicate {
    predicates.append(extraPredicate)
  }

  if !snapshot.isRecent {
    // Intervals ending on a boundary belong to the newer overlapping window.
    predicates.append(NSPredicate(format: "%K < %@", HKPredicateKeyPathEndDate, snapshot.windowEnd as NSDate))
  }

  if let cursor = checkpoint?.date {
    predicates.append(NSPredicate(format: "%K <= %@", HKPredicateKeyPathStartDate, cursor as NSDate))

    let anchors = checkpoint?.vitalAnchors ?? []
    let ids = Set(anchors.compactMap { UUID(uuidString: $0.id) })
    if !ids.isEmpty {
      let previousObjects = HKQuery.predicateForObjects(with: ids)
      predicates.append(NSCompoundPredicate(notPredicateWithSubpredicate: previousObjects))
    }
  }

  let pageSize: Int
  if limit > 0 {
    pageSize = limit
  } else {
    pageSize = 1000
  }

  let samples = try await querySample(
    healthKitStore: healthKitStore,
    type: type,
    sampleClass: sampleClass,
    unit: (),
    limit: pageSize,
    startDate: startDate,
    endDate: endDate,
    ascending: false,
    extraPredicates: predicates,
    options: [],
    transform: { sample, _ in sample }
  )

  let cursor = samples.map(\.startDate).min() ?? checkpoint?.date
  let boundarySamples = samples.filter { $0.startDate == cursor }
  var boundaryAnchors = boundarySamples.map { VitalAnchor(id: $0.uuid.uuidString) }
  if cursor == checkpoint?.date {
    let previousAnchors = checkpoint?.vitalAnchors ?? []
    boundaryAnchors = Array(Set(boundaryAnchors + previousAnchors))
  }

  let results = samples.compactMap { transform($0, unit) }
  let anchor = StoredAnchor(
    key: key,
    anchor: nil,
    date: cursor,
    vitalAnchors: boundaryAnchors,
    hasMore: samples.count == pageSize
  )
  return (results, anchor)
}

func sleepStitchingGap(sourceType: SourceType) -> TimeInterval {
  let gap: TimeInterval
  if sourceType == .phone {
    gap = 120 * 60
  } else {
    gap = 30 * 60
  }

  return gap
}

/// Complete only the groups changed by the seed query. Context never owns a daily anchor.
func completeSleepContext(
  _ seeds: [HKCategorySample],
  healthKitStore: HKHealthStore,
  bounds: Range<Date>,
  predicate: NSPredicate?
) async throws -> [HKCategorySample] {
  func groupKey(_ sample: HKCategorySample) -> SleepGroupKey {
    SleepGroupKey(
      bundleIdentifier: sample.sourceRevision.source.bundleIdentifier,
      productType: sample.sourceRevision.productType,
      metadata: sampleMetadataForSleepStitching(sample)
    )
  }

  var result: [UUID: HKCategorySample] = [:]
  for (key, group) in Dictionary(grouping: seeds, by: groupKey) {
    let gap = sleepStitchingGap(sourceType: key.sourceType)
    var lower = group.map(\.startDate).min()!
    var upper = group.map(\.endDate).max()!

    while true {
      try Task.checkCancellation()

      let start = max(bounds.lowerBound, lower.addingTimeInterval(-gap))
      let end = min(bounds.upperBound, upper.addingTimeInterval(gap))
      guard start < end else {
        break
      }

      // Exact-gap neighbours belong to the same session. At consent edges,
      // retain HealthKit's ordinary overlap eligibility instead of widening it.
      let leftEdge: NSPredicate
      if start > bounds.lowerBound {
        leftEdge = NSPredicate(format: "%K >= %@", HKPredicateKeyPathEndDate, start as NSDate)
      } else {
        leftEdge = HKQuery.predicateForSamples(withStart: start, end: nil, options: [])
      }

      let rightEdge: NSPredicate
      if end < bounds.upperBound {
        rightEdge = NSPredicate(format: "%K <= %@", HKPredicateKeyPathStartDate, end as NSDate)
      } else {
        rightEdge = HKQuery.predicateForSamples(withStart: nil, end: end, options: [])
      }

      let sleepType = HKCategoryType.categoryType(forIdentifier: .sleepAnalysis)!
      var predicates: [NSPredicate] = []
      if let predicate {
        predicates.append(predicate)
      }
      predicates.append(contentsOf: [leftEdge, rightEdge])

      let samples: [HKCategorySample] = try await querySample(
        healthKitStore: healthKitStore,
        type: sleepType,
        sampleClass: HKCategorySample.self,
        unit: (),
        startDate: nil,
        endDate: nil,
        extraPredicates: predicates,
        options: [],
        transform: { sample, _ in
          guard groupKey(sample) == key else {
            return nil
          }

          return sample
        }
      )

      for sample in samples {
        result[sample.uuid] = sample
      }

      let earliestStart = samples.map(\.startDate).min() ?? lower
      let nextLower = max(bounds.lowerBound, min(lower, earliestStart))
      let latestEnd = samples.map(\.endDate).max() ?? upper
      let nextUpper = min(bounds.upperBound, max(upper, latestEnd))
      if
        nextLower == lower,
        nextUpper == upper
      {
        break
      }

      lower = nextLower
      upper = nextUpper
    }

    // Preserve the existing overlap eligibility at explicit consent boundaries.
    for sample in group {
      result[sample.uuid] = sample
    }
  }

  return Array(result.values)
}
