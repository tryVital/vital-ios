import Foundation

extension VitalClient {
  /// Sign-outs started while the `identifyExternalUser` authenticate closure runs.
  ///
  /// Identification holds the session gate throughout, so these sign-outs cannot acquire it.
  /// Instead, they run while the scope is open, one at a time. When the closure returns,
  /// identification closes the scope, and waits for them before it continues. A sign-out started
  /// after that, e.g., by a task spawned in the closure but not awaited, acquires the gate normally.
  final class SignOutBarrierScope: @unchecked Sendable {
    private let lock = NSLock()
    private let serializer = ParkingLot()
    private var isOpen = true
    private var running = 0
    private var closeWaiter: CheckedContinuation<Void, Never>?

    /// - returns: `false` if the scope has been closed. The caller must acquire the gate instead.
    func enter() async throws -> Bool {
      let entered = lock.withLock { () -> Bool in
        guard isOpen else {
          return false
        }

        running += 1
        return true
      }

      guard entered else {
        return false
      }

      do {
        try await serializer.semaphore.acquire()
      } catch let error {
        finish()
        throw error
      }

      return true
    }

    func exit() {
      serializer.semaphore.release()
      finish()
    }

    /// Stops admitting sign-outs, and waits for the admitted ones.
    func close() async {
      await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        let mustWait = lock.withLock { () -> Bool in
          isOpen = false

          guard running > 0 else {
            return false
          }

          closeWaiter = continuation
          return true
        }

        if !mustWait {
          continuation.resume()
        }
      }
    }

    private func finish() {
      let waiter = lock.withLock { () -> CheckedContinuation<Void, Never>? in
        running -= 1

        guard running == 0 else {
          return nil
        }

        let waiter = closeWaiter
        closeWaiter = nil
        return waiter
      }

      waiter?.resume()
    }
  }

  @TaskLocal static var signOutBarrierScope: SignOutBarrierScope?

  /// Runs the app's authenticate closure, admitting `signOut()` calls made from it.
  static func withSignOutBarrier<T>(_ body: () async throws -> T) async throws -> T {
    let scope = SignOutBarrierScope()

    let result: Result<T, any Swift.Error>

    do {
      let value = try await $signOutBarrierScope.withValue(scope) {
        try await body()
      }
      result = .success(value)
    } catch let error {
      result = .failure(error)
    }

    await scope.close()

    return try result.get()
  }
}
