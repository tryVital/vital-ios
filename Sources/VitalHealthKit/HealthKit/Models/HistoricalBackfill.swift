import Foundation
import VitalCore

/// A durable historical query domain, independent of the daily HealthKit anchor.
struct HistoricalBackfill: Codable {
  var generation = UUID()
  let historyStart: Date
  let historyEnd: Date
  let recentStart: Date
  let timeZone: String
  let permissions: [String]
  let logStart: Date
  var windowEnd: Date
  var completed = false
  var failedAttempts = 0
  /// The backend pull this backfill reports to. `nil` until the backend tracks it.
  var pullID: UUID? = nil

  var calendar: Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: timeZone)!
    return calendar
  }

  var windowStart: Date {
    if windowEnd == historyEnd {
      return max(historyStart, recentStart)
    }

    let thirtyDaysEarlier = calendar.date(byAdding: .day, value: -30, to: windowEnd)!
    return max(historyStart, thirtyDaysEarlier)
  }

  var query: Range<Date> {
    windowStart ..< windowEnd
  }

  var isRecent: Bool {
    windowEnd == historyEnd
  }

  var isFinal: Bool {
    windowStart == historyStart
  }

  var emitsProgress: Bool {
    historyStart < Date.dateAgo(historyEnd, days: 30)
  }

  static func make(
    state: LocalSyncState,
    resource: VitalResource,
    permissions: [String],
    timeZone: TimeZone = .current
  ) -> HistoricalBackfill? {
    guard state.sampleQueryHistory else {
      return nil
    }

    let start = state.historicalStartDate(for: resource)
    let end = state.historicalEndDate
    guard start < end else {
      return nil
    }

    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = timeZone
    let endDay = calendar.startOfDay(for: end)
    let recent = calendar.date(byAdding: .day, value: -29, to: endDay)!

    return HistoricalBackfill(
      historyStart: start,
      historyEnd: end,
      recentStart: max(start, recent),
      timeZone: timeZone.identifier,
      permissions: permissions,
      logStart: Date(),
      windowEnd: end
    )
  }

  /// Workout streams upload to the workouts endpoint, so they report to the workouts pull
  /// and must register it with the same range.
  static func pullResource(for resource: VitalResource) -> VitalResource {
    switch resource {
    case .workoutStream:
      return .workout
    default:
      return resource
    }
  }

  mutating func advance() {
    failedAttempts = 0
    if isFinal {
      completed = true
    } else {
      windowEnd = windowStart
    }
  }

  /// Builds the progress marker for the prioritized window. `done` marks its last upload.
  func prioritizedWindow(done: Bool, reportsProgress: Bool = true) -> SDKPrioritizedWindow? {
    let calendar = self.calendar
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.calendar = calendar
    formatter.timeZone = calendar.timeZone
    formatter.dateFormat = "yyyy-MM-dd"

    guard
      isRecent,
      emitsProgress
    else {
      return nil
    }

    return SDKPrioritizedWindow(
      startDate: formatter.string(from: windowStart),
      endDate: formatter.string(from: windowEnd),
      done: done && reportsProgress
    )
  }
}

extension HistoricalBackfill {
  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    generation = try container.decode(UUID.self, forKey: .generation)
    historyStart = try container.decode(Date.self, forKey: .historyStart)
    historyEnd = try container.decode(Date.self, forKey: .historyEnd)
    recentStart = try container.decode(Date.self, forKey: .recentStart)
    timeZone = try container.decode(String.self, forKey: .timeZone)
    permissions = try container.decode([String].self, forKey: .permissions)
    logStart = try container.decode(Date.self, forKey: .logStart)
    windowEnd = try container.decode(Date.self, forKey: .windowEnd)
    completed = try container.decode(Bool.self, forKey: .completed)
    failedAttempts = try container.decodeIfPresent(Int.self, forKey: .failedAttempts) ?? 0
    pullID = try container.decodeIfPresent(UUID.self, forKey: .pullID)
  }
}
