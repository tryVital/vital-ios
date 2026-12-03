import Foundation

public struct TaggedPayload: Encodable {
  public let prioritizedWindow: SDKPrioritizedWindow?
  public let historicalPullID: UUID?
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
    historicalPullID: UUID? = nil
  ) {
    self.prioritizedWindow = prioritizedWindow
    self.historicalPullID = historicalPullID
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
