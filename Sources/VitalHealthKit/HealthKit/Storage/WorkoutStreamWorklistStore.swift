import Foundation
@_spi(VitalSDKInternals) import VitalCore

actor WorkoutStreamWorklistStore {
  static let shared = WorkoutStreamWorklistStore()

  private let storage: VitalGistStorage

  init(storage: VitalGistStorage = .shared) {
    self.storage = storage
  }

  func enqueue(_ workouts: [WorkoutPatch.Workout], lane: SyncLane) {
    let items = workouts.compactMap { WorkoutStreamWorkItem($0, lane: lane) }
    guard items.isEmpty == false else {
      return
    }

    var state = loadState()

    for item in items {
      if let index = state.items.firstIndex(where: { $0.id == item.id && $0.lane == lane }) {
        state.items[index] = item
      } else {
        state.items.append(item)
      }
    }

    saveState(state)
  }

  func snapshot() -> [WorkoutStreamWorkItem] {
    loadState().items
  }

  func snapshot(lane: SyncLane) -> [WorkoutStreamWorkItem] {
    loadState().items.filter { $0.lane == lane }
  }

  func writeDiagnosticSnapshot(to url: URL) throws {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(),
      withIntermediateDirectories: true
    )
    try encoder.encode(loadState()).write(to: url, options: .atomic)
  }

  func remove(_ ids: some Sequence<UUID>, lane: SyncLane) {
    let idSet = Set(ids)
    guard idSet.isEmpty == false else {
      return
    }

    var state = loadState()
    state.items.removeAll { $0.lane == lane && idSet.contains($0.id) }
    saveState(state)
  }

  func complete(_ ids: [UUID], lane: SyncLane) {
    remove(ids, lane: lane)
  }

  private func loadState() -> WorkoutStreamWorklistState {
    storage.get(WorkoutStreamWorklistGistKey.self) ?? WorkoutStreamWorklistState()
  }

  private func saveState(_ state: WorkoutStreamWorklistState) {
    try? storage.set(state.items.isEmpty ? nil : state, for: WorkoutStreamWorklistGistKey.self)
  }
}

struct WorkoutStreamWorkItem: Codable, Equatable, Sendable {
  let id: UUID
  let lane: SyncLane
  let startDate: Date
  let endDate: Date
  let sourceBundle: String
  let productType: String?
  let sport: String
  let metadata: [String: String]

  init(
    id: UUID,
    lane: SyncLane,
    startDate: Date,
    endDate: Date,
    sourceBundle: String,
    productType: String?,
    sport: String,
    metadata: [String: String]
  ) {
    self.id = id
    self.lane = lane
    self.startDate = startDate
    self.endDate = endDate
    self.sourceBundle = sourceBundle
    self.productType = productType
    self.sport = sport
    self.metadata = metadata
  }

  init?(_ workout: WorkoutPatch.Workout, lane: SyncLane) {
    guard let id = workout.id else {
      return nil
    }

    self.init(
      id: id,
      lane: lane,
      startDate: workout.startDate,
      endDate: workout.endDate,
      sourceBundle: workout.sourceBundle,
      productType: workout.productType,
      sport: workout.sport,
      metadata: workout.metadata
    )
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decode(UUID.self, forKey: .id)
    // The original worklist had a single queue, which rolling sync continues to drain.
    lane = try container.decodeIfPresent(SyncLane.self, forKey: .lane) ?? .rolling
    startDate = try container.decode(Date.self, forKey: .startDate)
    endDate = try container.decode(Date.self, forKey: .endDate)
    sourceBundle = try container.decode(String.self, forKey: .sourceBundle)
    productType = try container.decodeIfPresent(String.self, forKey: .productType)
    sport = try container.decode(String.self, forKey: .sport)
    metadata = try container.decode([String: String].self, forKey: .metadata)
  }
}

private struct WorkoutStreamWorklistState: Codable {
  var items: [WorkoutStreamWorkItem] = []
}

private enum WorkoutStreamWorklistGistKey: GistKey {
  typealias T = WorkoutStreamWorklistState
  static let identifier = "vital_workout_stream_worklist"
}
