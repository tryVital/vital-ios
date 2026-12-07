import HealthKit
import UIKit
import Foundation

public enum SyncContextTag: Int, Codable {
  case foreground = 0
  case background = 1
  case healthKit = 2
  case processingTask = 3
  case historicalStage = 4
  case barUnavailable = 5
  case lowPowerMode = 6
  case maintenanceTask = 7
  case manual = 8
  case appLaunching = 9
  case appTerminating = 10
}

struct BackgroundDeliveryPayload: CustomStringConvertible {
  let resources: [RemappedVitalResource]
  let deadline: DispatchTime
  let completion: (Completion) -> Void

  init(
    resources: [RemappedVitalResource],
    deadline: DispatchTime = backgroundSyncDeadline(),
    completion: @escaping (Completion) -> Void
  ) {
    self.resources = resources
    self.deadline = deadline
    self.completion = completion
  }

  var description: String {
    "\(resources.map(\.wrapped.logDescription).joined(separator: ",")))"
  }

  enum Completion {
    case cancelled
    case completed
  }
}

/// The HealthKit completion handlers of one set of observers that have not been called yet.
///
/// HealthKit backs off background delivery when completion handlers are not called. When the
/// observers are replaced, their listener is cancelled, and payloads still buffered in its stream
/// are dropped. Closing calls their handlers, and the handler of any callout that arrives before
/// the queries are stopped. Each handler is called exactly once.
final class PendingDeliveries: @unchecked Sendable {
  private let lock = NSLock()
  private var handlers: [UUID: () -> Void] = [:]
  private var isClosed = false

  /// - returns: A payload that calls `handler` once completed, or `nil` if closed, in which case
  ///   `handler` has been called.
  func payload(
    resources: [RemappedVitalResource],
    handler: @escaping () -> Void
  ) -> BackgroundDeliveryPayload? {
    let id = UUID()

    let added = lock.withLock { () -> Bool in
      guard !isClosed else {
        return false
      }

      handlers[id] = handler
      return true
    }

    guard added else {
      handler()
      return nil
    }

    return BackgroundDeliveryPayload(resources: resources) { [self] completion in
      let handler = lock.withLock { handlers.removeValue(forKey: id) }

      if completion == .completed {
        handler?()
      }
    }
  }

  /// Calls every pending handler, and those of later payloads right away.
  func close() {
    let pending = lock.withLock { () -> [() -> Void] in
      isClosed = true
      defer { handlers = [:] }
      return Array(handlers.values)
    }

    for handler in pending {
      handler()
    }
  }
}
