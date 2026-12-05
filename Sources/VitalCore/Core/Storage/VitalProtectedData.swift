import Foundation

/// Whether data protected until first unlock is accessible.
///
/// UserDefaults and Keychain items with `accessibleAfterFirstUnlock` are inaccessible after a
/// device reboot, until the user first unlocks the device. UserDefaults reads empty during this
/// window, so state derived from it must not be acted upon, nor written back.
///
/// The check writes a probe file with `completeUntilFirstUserAuthentication` protection.
/// Once accessible, the data stays accessible until the device reboots, so a positive result is
/// cached for the lifetime of the process.
@_spi(VitalSDKInternals)
public enum VitalProtectedData {
  private static let lock = NSLock()
  private static var knownAvailable = false

  public static var isAvailableAfterFirstUnlock: Bool {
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
