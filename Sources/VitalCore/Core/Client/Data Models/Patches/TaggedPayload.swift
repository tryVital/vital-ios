import Foundation

public struct TaggedPayload: Encodable {
  public let prioritizedWindow: SDKPrioritizedWindow?
  public let historicalPullID: UUID?
  public let skippedWindows: [SDKSkippedWindow]?
  public let stage: String
  public let startDate: Date?
  public let endDate: Date?
  public let timeZone: String
  public let provider: Provider.Slug
  public let data: VitalAnyEncodable
  public let isFinalChunk: Bool

  enum CodingKeys: String, CodingKey {
    case prioritizedWindow
    case historicalPullID = "historical_pull_id"
    case skippedWindows
    case stage
    case startDate
    case endDate
    case timeZone
    case provider
    case data
    case isFinalChunk
  }

  public init(
    stage: Stage = .daily,
    timeZone: TimeZone,
    provider: Provider.Slug = .manual,
    data: VitalAnyEncodable,
    isFinalChunk: Bool = true,
    prioritizedWindow: SDKPrioritizedWindow? = nil,
    historicalPullID: UUID? = nil,
    skippedWindows: [SDKSkippedWindow]? = nil
  ) {
    self.prioritizedWindow = prioritizedWindow
    self.historicalPullID = historicalPullID
    self.skippedWindows = skippedWindows
    self.provider = provider
    self.data = data
    self.timeZone = timeZone.identifier
    self.isFinalChunk = isFinalChunk

    switch stage {
      case .daily:
        self.stage = "daily"
        self.startDate = nil
        self.endDate = nil
        
      case let .historical(start: startDate, end: endDate):
        self.stage = "historical"
        self.startDate = startDate
        self.endDate = endDate
    }
  }
}

public extension TaggedPayload {
  enum Stage: CustomStringConvertible {
    case daily
    case historical(start: Date, end: Date)
    
    public var isDaily: Bool {
      switch self {
        case .daily:
          return true
        case .historical:
          return false
      }
    }
    
    public var description: String {
      switch self {
        case .daily:
          return "daily"
        case let .historical(start: startDate, end: endDate):
          return "historical: \(startDate) - \(endDate)"
      }
    }
  }
}


/// Upload progress for the prioritized window, the most recent historical window.
public struct SDKPrioritizedWindow: Encodable {
  public let startDate: String
  public let endDate: String

  /// Indicates that this upload is the last upload of the prioritized window.
  public let done: Bool

  public init(startDate: String, endDate: String, done: Bool) {
    self.startDate = startDate
    self.endDate = endDate
    self.done = done
  }
}

/// A historical window the SDK skipped after irrecoverable failures.
/// Reported on the pull's final upload; the backend marks the historical pull as failed.
public struct SDKSkippedWindow: Codable, Equatable {
  public static let maxErrorDetailsLength = 1024

  public let startDate: Date
  public let endDate: Date
  public let errorType: String
  public let errorDetails: String

  public init(startDate: Date, endDate: Date, errorType: String, errorDetails: String) {
    self.startDate = startDate
    self.endDate = endDate
    self.errorType = errorType

    // The backend counts Unicode code points.
    var scalars = String.UnicodeScalarView()
    scalars.append(contentsOf: errorDetails.unicodeScalars.prefix(Self.maxErrorDetailsLength))
    self.errorDetails = String(scalars)
  }
}
