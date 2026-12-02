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
  var predicates = extraPredicate.map { [$0] } ?? []
  if !snapshot.isRecent {
    // Intervals ending on a boundary belong to the newer overlapping window.
    predicates.append(NSPredicate(format: "%K < %@", HKPredicateKeyPathEndDate, snapshot.windowEnd as NSDate))
  }
  if let cursor = checkpoint?.date {
    predicates.append(NSPredicate(format: "%K <= %@", HKPredicateKeyPathStartDate, cursor as NSDate))
    let ids = Set((checkpoint?.vitalAnchors ?? []).compactMap { UUID(uuidString: $0.id) })
    if !ids.isEmpty {
      predicates.append(NSCompoundPredicate(notPredicateWithSubpredicate: HKQuery.predicateForObjects(with: ids)))
    }
  }
  let pageSize = limit > 0 ? limit : 1000
  let samples = try await querySample(healthKitStore: healthKitStore, type: type, sampleClass: sampleClass,
    unit: (), limit: pageSize, startDate: startDate, endDate: endDate, ascending: false,
    extraPredicates: predicates, options: [], transform: { sample, _ in sample })
  let cursor = samples.map(\.startDate).min() ?? checkpoint?.date
  var boundary = samples.filter { $0.startDate == cursor }.map { VitalAnchor(id: $0.uuid.uuidString) }
  if cursor == checkpoint?.date { boundary = Array(Set(boundary + (checkpoint?.vitalAnchors ?? []))) }
  return (samples.compactMap { transform($0, unit) }, StoredAnchor(key: key, anchor: nil, date: cursor,
    vitalAnchors: boundary, hasMore: samples.count == pageSize))
}

func sleepStitchingGap(sourceType: SourceType) -> TimeInterval {
  sourceType == .phone ? 120 * 60 : 30 * 60
}

/// Complete only the groups changed by the seed query. Context never owns a daily anchor.
func completeSleepContext(
  _ seeds: [HKCategorySample], healthKitStore: HKHealthStore,
  bounds: Range<Date>, predicate: NSPredicate?
) async throws -> [HKCategorySample] {
  func groupKey(_ sample: HKCategorySample) -> SleepGroupKey {
    SleepGroupKey(bundleIdentifier: sample.sourceRevision.source.bundleIdentifier,
      productType: sample.sourceRevision.productType, metadata: sampleMetadataForSleepStitching(sample))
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
      guard start < end else { break }
      // Exact-gap neighbours belong to the same session. At consent edges,
      // retain HealthKit's ordinary overlap eligibility instead of widening it.
      let leftEdge = start > bounds.lowerBound
        ? NSPredicate(format: "%K >= %@", HKPredicateKeyPathEndDate, start as NSDate)
        : HKQuery.predicateForSamples(withStart: start, end: nil, options: [])
      let rightEdge = end < bounds.upperBound
        ? NSPredicate(format: "%K <= %@", HKPredicateKeyPathStartDate, end as NSDate)
        : HKQuery.predicateForSamples(withStart: nil, end: end, options: [])
      let samples = try await querySample(healthKitStore: healthKitStore, type: HKCategoryType.categoryType(forIdentifier: .sleepAnalysis)!,
        sampleClass: HKCategorySample.self, unit: (), startDate: nil, endDate: nil,
        extraPredicates: (predicate.map { [$0] } ?? []) + [leftEdge, rightEdge], options: [],
        transform: { sample, _ in groupKey(sample) == key ? sample : nil })
      for sample in samples { result[sample.uuid] = sample }
      let nextLower = max(bounds.lowerBound, min(lower, samples.map(\.startDate).min() ?? lower))
      let nextUpper = min(bounds.upperBound, max(upper, samples.map(\.endDate).max() ?? upper))
      if nextLower == lower && nextUpper == upper { break }
      lower = nextLower
      upper = nextUpper
    }
    // Preserve the existing overlap eligibility at explicit consent boundaries.
    for sample in group { result[sample.uuid] = sample }
  }
  return Array(result.values)
}
