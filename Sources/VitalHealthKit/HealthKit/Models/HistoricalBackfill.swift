import CryptoKit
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
  /// Set when the window was skipped after irrecoverable failures but not yet reported.
  /// The window only advances after its `failed_window` upload succeeds.
  var skippedFailure: WindowFailure? = nil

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

  /// The resource whose backend pull this resource's history reports to.
  ///
  /// Workout streams upload to the workouts endpoint (`/summary/workouts`), so `.workout` and
  /// `.workoutStream` share one `workouts` pull: the same history range, one `HistoricalPull`
  /// record, and one pull ID.
  ///
  /// When streams are enabled, the `.workout` resource does not report progress. The
  /// `.workoutStream` resource closes out the pull: it sends `prioritized_window.done` on the
  /// last upload of its recent window and `is_final_chunk` on the last upload of its oldest
  /// window. Its windows always upload, even with an empty worklist, so these markers are
  /// never skipped. Within a window, workouts run before streams (by `VitalResource.priority`),
  /// so the stream window drains the workouts that window enqueued. See
  /// `HistoricalBackfillCoordinator.syncHistoricalWindows`.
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
    skippedFailure = nil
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
    skippedFailure = try container.decodeIfPresent(WindowFailure.self, forKey: .skippedFailure)
  }
}

/// The backend's tracking of one historical pull, shared by every resource that reports to it.
/// See `HistoricalBackfill.pullResource(for:)`.
struct HistoricalPull: Codable, Equatable {
  let historyStart: Date
  let historyEnd: Date
  /// Sent with every registration of this pull. The backend returns the same pull ID for the
  /// same key whatever the pull's status, so both lanes and retries, even after the final
  /// upload, never reset the pull.
  var idempotencyKey = UUID()
  /// `nil` until the backend tracks the pull, or after it rejected the pull with a coded 409.
  var pullID: UUID? = nil

  init(historyStart: Date, historyEnd: Date, idempotencyKey: UUID = UUID(), pullID: UUID? = nil) {
    self.historyStart = historyStart
    self.historyEnd = historyEnd
    self.idempotencyKey = idempotencyKey
    self.pullID = pullID
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    historyStart = try container.decode(Date.self, forKey: .historyStart)
    historyEnd = try container.decode(Date.self, forKey: .historyEnd)
    idempotencyKey = try container.decodeIfPresent(UUID.self, forKey: .idempotencyKey) ?? UUID()
    pullID = try container.decodeIfPresent(UUID.self, forKey: .pullID)
  }

  /// The legacy single-query stage stores no pull, so it derives its key from what it registers:
  /// registering the same backfill type and range again is idempotent.
  static func legacyIdempotencyKey(_ backfillType: BackfillType, query: Range<Date>) -> UUID {
    let start = query.lowerBound.timeIntervalSinceReferenceDate.bitPattern
    let end = query.upperBound.timeIntervalSinceReferenceDate.bitPattern
    let name = "\(backfillType.rawValue)/\(start)/\(end)"
    let digest = Array(SHA256.hash(data: Data(name.utf8)))

    var bytes = Array(digest.prefix(16))
    // RFC 4122 name-based layout: version 5 (SHA-based), variant 1.
    bytes[6] = (bytes[6] & 0x0F) | 0x50
    bytes[8] = (bytes[8] & 0x3F) | 0x80

    return UUID(uuid: (
      bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
      bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
    ))
  }
}

/// Why a historical window was skipped, as reported in `failed_window`.
struct WindowFailure: Codable, Equatable {
  let errorType: String
  let errorDetails: String
}
