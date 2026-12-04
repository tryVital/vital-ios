import UIKit
@_spi(VitalSDKInternals) import VitalCore

/// Retries work that failed because the Keychain is inaccessible before the first device unlock.
///
/// The work is retried when protected data becomes available. Only one retry is pending at a time:
/// scheduling again replaces the pending one.
final class UnlockRetry: @unchecked Sendable {
  private let notificationCenter: NotificationCenter
  private let lock = NSLock()
  private var observer: NSObjectProtocol?

  init(notificationCenter: NotificationCenter = .default) {
    self.notificationCenter = notificationCenter
  }

  var isPending: Bool {
    lock.withLock { observer != nil }
  }

  /// Call after `attempt` has failed with `VitalKeychainError.interactionNotAllowed`.
  func schedule(_ attempt: @escaping () throws -> Void) {
    let newObserver = notificationCenter.addObserver(
      forName: UIApplication.protectedDataDidBecomeAvailableNotification,
      object: nil,
      queue: nil
    ) { [weak self] _ in
      self?.retry(attempt)
    }

    let previousObserver = lock.withLock {
      let previous = observer
      observer = newObserver
      return previous
    }

    if let previousObserver {
      notificationCenter.removeObserver(previousObserver)
    }

    // Protected data may have become available between the failed attempt and the registration.
    // Retry once now, so that the unlock cannot be missed.
    retry(attempt)
  }

  func cancel() {
    let currentObserver = lock.withLock {
      let current = observer
      observer = nil
      return current
    }

    if let currentObserver {
      notificationCenter.removeObserver(currentObserver)
    }
  }

  private func retry(_ attempt: () throws -> Void) {
    do {
      try attempt()
      cancel()

    } catch VitalKeychainError.interactionNotAllowed {
      // Still locked. Keep waiting for protected data.

    } catch let error {
      cancel()
      VitalLogger.healthKit.error("retry after unlock failed: \(error)", source: "UnlockRetry")
    }
  }
}
