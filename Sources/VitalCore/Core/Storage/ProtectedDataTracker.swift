import Foundation
import Combine
import UIKit

/// Tracks whether data protected until first unlock is accessible.
///
/// UserDefaults and Keychain items with `accessibleAfterFirstUnlock` are inaccessible after a
/// device reboot, until the user first unlocks the device. UserDefaults reads empty during this
/// window, so state derived from it must not be acted upon, nor written back.
///
/// This is the only place that observes protected data becoming available. Work that cannot run
/// before first unlock registers with `isAvailable(orOnceAvailable:)`, instead of observing
/// `protectedDataDidBecomeAvailableNotification` itself.
@_spi(VitalSDKInternals)
public final class ProtectedDataTracker: @unchecked Sendable {
  public static let shared = ProtectedDataTracker()

  private let probe: () -> Bool
  private let lock = NSLock()
  private var handlers: [UUID: () -> Void] = [:]
  private var isDeliveryScheduled = false
  private var cancellables: Set<AnyCancellable> = []

  /// - parameter probe: Must keep returning `true` once it has returned `true`.
  public init(
    notificationCenter: NotificationCenter = .default,
    probe: @escaping () -> Bool = ProtectedDataProbe.isAvailableAfterFirstUnlock
  ) {
    self.probe = probe

    // The unlock notification is not delivered while the app is suspended. Checking again when
    // entering the foreground covers a missed one.
    notificationCenter.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)
      .merge(with: notificationCenter.publisher(for: UIApplication.willEnterForegroundNotification))
      .sink { [weak self] _ in
        self?.recheck()
      }
      .store(in: &cancellables)
  }

  /// Whether protected data is available.
  ///
  /// If it is, any `isAvailable(orOnceAvailable:)` handlers that have not run yet are run on the
  /// main queue.
  public var isAvailable: Bool {
    let available = probe()

    if available {
      scheduleDeliveryIfNeeded()
    }

    return available
  }

  /// Returns `true` if protected data is available. Otherwise, returns `false`, and calls
  /// `handler` once protected data becomes available.
  ///
  /// The handler is never called if this returns `true`, even if protected data became
  /// available only after the caller's own failed attempt. The caller must handle that case.
  ///
  /// The handler is called outside of any lock: on the main queue, or on the thread delivering
  /// the unlock or foreground notification.
  public func isAvailable(orOnceAvailable handler: @escaping () -> Void) -> Bool {
    let token = UUID()

    // Registered before probing: if protected data becomes available after the probe, the
    // handler is called. If it became available before the probe, the probe sees it.
    lock.withLock {
      handlers[token] = handler
    }

    guard probe() else {
      return false
    }

    let removed = lock.withLock {
      handlers.removeValue(forKey: token)
    }

    if removed == nil {
      // Already being delivered. The handler runs, so report it as pending.
      return false
    }

    scheduleDeliveryIfNeeded()
    return true
  }

  /// Checks protected data again, and calls the pending handlers if it is available.
  public func recheck() {
    guard probe() else {
      return
    }

    let pending = lock.withLock {
      let pending = handlers
      handlers = [:]
      isDeliveryScheduled = false
      return pending
    }

    guard !pending.isEmpty else {
      return
    }

    VitalLogger.core.info("available; resuming \(pending.count) deferred", source: "ProtectedData")

    for handler in pending.values {
      handler()
    }
  }

  private func scheduleDeliveryIfNeeded() {
    let shouldSchedule = lock.withLock {
      guard !handlers.isEmpty, !isDeliveryScheduled else {
        return false
      }

      isDeliveryScheduled = true
      return true
    }

    guard shouldSchedule else {
      return
    }

    // Callers may be holding locks that the handlers need.
    DispatchQueue.main.async { [weak self] in
      self?.recheck()
    }
  }
}

/// Checks whether data protected until first unlock is accessible.
///
/// The check writes a probe file with `completeUntilFirstUserAuthentication` protection.
/// Once accessible, the data stays accessible until the device reboots, so a positive result is
/// cached for the lifetime of the process.
///
/// `UIApplication.isProtectedDataAvailable` is not a substitute: it reflects `complete`
/// protection, which is lost every time the device locks, and is main-thread only.
@_spi(VitalSDKInternals)
public enum ProtectedDataProbe {
  private static let lock = NSLock()
  private static var knownAvailable = false

  public static func isAvailableAfterFirstUnlock() -> Bool {
    let known = lock.withLock { knownAvailable }

    if known {
      return true
    }

    let result = probe()

    if result == .available {
      lock.withLock { knownAvailable = true }
    }

    return result != .unavailable
  }

  private enum ProbeResult {
    case available
    case unavailable
    /// The probe failed for a reason other than data protection. Assumed available, but
    /// not cached, so the probe runs again.
    case unknown
  }

  private static func probe() -> ProbeResult {
    let url = VitalGistStorage.defaultDirectoryURL
      .appendingPathComponent("protected_data_probe", isDirectory: false)

    do {
      _ = try Data(contentsOf: url)
      return .available

    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      // Not created yet. Create it below.

    } catch let error {
      VitalLogger.core.info("inaccessible: \(error)", source: "ProtectedData")
      return .unavailable
    }

    do {
      try FileManager.default.createDirectory(
        at: VitalGistStorage.defaultDirectoryURL,
        withIntermediateDirectories: true
      )

      // Creating a file of this protection class fails before first unlock.
      try Data().write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
      return .available

    } catch let error as CocoaError where error.code == .fileWriteOutOfSpace {
      // Not a data protection failure. Treating it as one would block sync and sign-in.
      VitalLogger.core.error("probe not created: \(error)", source: "ProtectedData")
      return .unknown

    } catch let error {
      VitalLogger.core.info("inaccessible: \(error)", source: "ProtectedData")
      return .unavailable
    }
  }
}
