import Foundation
import VitalCore

/// A durable historical query domain, independent of the daily HealthKit anchor.
struct HistoricalBackfill: Codable {
  var generation = UUID()
  let pullId: UUID
  let historyStart: Date
  let historyEnd: Date
  let recentStart: Date
  let timeZone: String
  let permissions: [String]
  let logStart: Date
  var windowEnd: Date
  var completed = false

  var calendar: Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: timeZone)!
    return calendar
  }

  var windowStart: Date {
    if windowEnd == historyEnd { return max(historyStart, recentStart) }
    return max(historyStart, calendar.date(byAdding: .day, value: -30, to: windowEnd)!)
  }

  var query: Range<Date> { windowStart ..< windowEnd }
  var isRecent: Bool { windowEnd == historyEnd }
  var isFinal: Bool { windowStart == historyStart }
  var emitsProgress: Bool { historyStart < Date.dateAgo(historyEnd, days: 30) }

  static func make(state: LocalSyncState, resource: VitalResource, permissions: [String], timeZone: TimeZone = .current) -> HistoricalBackfill? {
    guard state.sampleQueryHistory, let pullId = state.historicalPullId else { return nil }
    let start = state.historicalStartDate(for: resource)
    let end = state.historicalEndDate
    guard start < end else { return nil }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = timeZone
    let recent = calendar.date(byAdding: .day, value: -29, to: calendar.startOfDay(for: end))!
    return HistoricalBackfill(pullId: pullId, historyStart: start, historyEnd: end,
      recentStart: max(start, recent), timeZone: timeZone.identifier, permissions: permissions,
      logStart: Date(), windowEnd: end)
  }

  mutating func advance() {
    if isFinal { completed = true } else { windowEnd = windowStart }
  }

  func upload(isLastBatch: Bool, reportsProgress: Bool = true) -> SDKHistoricalUpload {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.calendar = calendar
    formatter.timeZone = calendar.timeZone
    formatter.dateFormat = "yyyy-MM-dd"
    let chunk = isRecent && emitsProgress ? SDKHistoricalChunk(
      startDate: formatter.string(from: windowStart), endDate: formatter.string(from: windowEnd),
      isLastBatch: isLastBatch && reportsProgress) : nil
    return SDKHistoricalUpload(historicalPullId: pullId, historicalChunk: chunk)
  }
}
