import HealthKit

/// Tracks sample types whose HealthKit background delivery could not be enabled.
///
/// Enablement can fail transiently, e.g., when the app is launched in the background before the
/// device is first unlocked. The observer queries are still running, so only the enablement itself
/// needs to be retried, without reconfiguring the observers.
final class BackgroundDeliveryEnablement: @unchecked Sendable {
  enum State {
    case enabled
    case enabling
    case failed
  }

  private let lock = NSLock()
  private var nextAttemptID = 0
  private var latestAttemptIDs: [HKSampleType: Int] = [:]
  private var failedSampleTypes: Set<HKSampleType> = []
  private var enabledSampleTypes: Set<HKSampleType> = []

  var failures: Set<HKSampleType> {
    lock.withLock { failedSampleTypes }
  }

  /// The state of every sample type with an attempt since the last reset.
  var states: [HKSampleType: State] {
    lock.withLock {
      var states: [HKSampleType: State] = [:]

      for sampleType in latestAttemptIDs.keys {
        if enabledSampleTypes.contains(sampleType) {
          states[sampleType] = .enabled
        } else if failedSampleTypes.contains(sampleType) {
          states[sampleType] = .failed
        } else {
          states[sampleType] = .enabling
        }
      }

      return states
    }
  }

  /// Starts an attempt to enable background delivery for the sample type.
  /// Only the result of the latest attempt for each sample type is recorded.
  func beginAttempt(for sampleType: HKSampleType) -> Int {
    lock.withLock {
      nextAttemptID += 1
      latestAttemptIDs[sampleType] = nextAttemptID
      return nextAttemptID
    }
  }

  func recordResult(succeeded: Bool, for sampleType: HKSampleType, attemptID: Int) {
    lock.withLock {
      // Results from superseded attempts, or from before a reset, are stale.
      guard latestAttemptIDs[sampleType] == attemptID else {
        return
      }

      if succeeded {
        failedSampleTypes.remove(sampleType)
        enabledSampleTypes.insert(sampleType)
      } else {
        failedSampleTypes.insert(sampleType)
        enabledSampleTypes.remove(sampleType)
      }
    }
  }

  /// Forgets the sample types no longer observed. Their attempts in flight become stale.
  ///
  /// The sample types still observed keep their state, since they are not registered again
  /// while their registration from earlier in this run holds.
  func retain(only sampleTypes: Set<HKSampleType>) {
    lock.withLock {
      latestAttemptIDs = latestAttemptIDs.filter { sampleTypes.contains($0.key) }
      failedSampleTypes.formIntersection(sampleTypes)
      enabledSampleTypes.formIntersection(sampleTypes)
    }
  }

  /// Forgets all attempts, e.g., on sign-out.
  func reset() {
    lock.withLock {
      latestAttemptIDs.removeAll()
      failedSampleTypes.removeAll()
      enabledSampleTypes.removeAll()
    }
  }
}
