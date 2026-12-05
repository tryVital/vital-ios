import Foundation
import os.log
import Combine
import UIKit

struct Credentials: Equatable, Hashable {
  let apiKey: String
  let environment: Environment
}

@_spi(VitalSDKInternals)
public struct VitalCoreConfiguration {
  public let apiVersion: String
  let apiClient: APIClient
  public let environment: Environment
  public let authStrategy: ConfigurationStrategy
}

@_spi(VitalSDKInternals)
public enum ConfigurationStrategy: Hashable, Codable {
  case apiKey(String, Environment)
  case jwt(Environment)

  public var environment: Environment {
    switch self {
    case let .apiKey(_, environment):
      return environment
    case let .jwt(environment):
      return environment
    }
  }
}

public enum Environment: Equatable, Hashable, Codable, CustomStringConvertible, Sendable {
  public enum Region: String, Equatable, Hashable, Codable, Sendable {
    case eu
    case us
    
    var name: String {
      switch self {
        case .eu:
          return "eu"
        case .us:
          return "us"
      }
    }
  }
  
  case dev(Region)
  case sandbox(Region)
  case production(Region)

  case local(Region)

  init?(environment: String, region: String) {
    switch(environment, region) {
    case ("production", "us"), ("prd", "us"):
      self = .production(.us)
    case ("production", "eu"), ("prd", "eu"):
      self = .production(.eu)
    case ("sandbox", "us"), ("stg", "us"):
      self = .sandbox(.us)
    case ("sandbox", "eu"), ("stg", "eu"):
      self = .sandbox(.eu)
    case ("dev", "us"):
      self = .dev(.us)
    case ("dev", "eu"):
      self = .dev(.eu)
    case ("local", "eu"):
      self = .local(.eu)
    case ("local", "eu"):
      self = .local(.eu)
      case (_, _):
        return nil
    }
  }

  var host: String {
    switch self {
      case .dev(.eu):
        return "https://api.dev.eu.junction.com"
      case .dev(.us):
        return "https://api.dev.us.junction.com"
      case .sandbox(.eu):
        return "https://api.sandbox.eu.junction.com"
      case .sandbox(.us):
        return "https://api.sandbox.us.junction.com"
      case .production(.eu):
        return "https://api.eu.junction.com"
      case .production(.us):
        return "https://api.us.junction.com"
      case .local:
        return "http://localhost:8000"
    }
  }

  var apiAuthBaseUrl: String {
    switch self {
      case .dev(.eu):
        return "https://auth.dev.eu.junction.com"
      case .dev(.us):
        return "https://auth.dev.us.junction.com"
      case .sandbox(.eu):
        return "https://auth.sandbox.eu.junction.com"
      case .sandbox(.us):
        return "https://auth.sandbox.us.junction.com"
      case .production(.eu):
        return "https://auth.eu.junction.com"
      case .production(.us):
        return "https://auth.us.junction.com"
      case .local:
        return "http://localhost:8000/auth"
    }
  }

  var name: String {
    switch self {
      case .dev:
        return "dev"
      case .sandbox:
        return "sandbox"
      case .production:
        return "production"
      case .local:
        return "local"
    }
  }
  
  var region: Region {
    switch self {
      case .dev(let region):
        return region
      case .sandbox(let region):
        return region
      case .production(let region):
        return region
      case .local(let region):
        return region
    }
  }

  public var description: String {
    "\(name) - \(region.name)"
  }
}

@_spi(VitalSDKInternals)
public let health_secureStorageKey: String = "health_secureStorageKey"

public enum AuthenticateRequest {
  case apiKey(key: String, userId: String, Environment)
  case signInToken(rawToken: String)
}

@objc public class VitalClient: NSObject {
  public static let sdkVersion = "1.10.0"

  @_spi(VitalSDKInternals)
  public let configuration: ProtectedBox<VitalCoreConfiguration>

  let jwtAuth: VitalJWTAuth

  // @testable
  internal var storage: VitalCoreStorage

  // Moments that would materially affect `VitalClient.Type.status`.
  let statusDidChange = PassthroughSubject<Void, Never>()

  private static var client: VitalClient?
  private static let clientInitLock = NSLock()
  private static let automaticConfigurationLock = NSLock()
  private var cancellables: Set<AnyCancellable> = []

  // Get: runSignoutTasks()
  // Set: registerSignoutTask()
  private var preSignoutTasks: [@Sendable () async -> Void] = []
  private var postSignoutTasks: [@Sendable () async -> Void] = []

  private static let sessionParkingLot = ParkingLot()

  public static var shared: VitalClient {
    let sharedClient = sharedNoAutoConfig

    // Try to auto-configure the SDK whenever a customer gets a reference to `VitalClient`.
    // This is a no-op when the SDK is in a configured state.
    automaticConfiguration()

    return sharedClient
  }

  internal static var sharedNoAutoConfig: VitalClient {
    let sharedClient = clientInitLock.withLock {
      guard let value = client else {
        let newClient = VitalClient()
        Self.client = newClient
        return newClient
      }

      return value
    }

    return sharedClient
  }

  // @testable
  internal static func setClient(_ client: VitalClient?) {
    clientInitLock.withLock { Self.client = client }
  }

  @_spi(VitalSDKInternals)
  public func registerSignoutTask(
    _ action: @Sendable @escaping () async -> Void,
    completion: @Sendable @escaping () async -> Void
  ) {
    Self.clientInitLock.withLock {
      self.preSignoutTasks.append(action)
      self.postSignoutTasks.append(completion)
    }
  }

  private func runSignoutTasks(pre: Bool) async {
    let tasks = Self.clientInitLock.withLock { pre ? preSignoutTasks : postSignoutTasks }

    await withTaskGroup(of: Void.self) { group in
      for task in tasks {
        group.addTask(priority: .userInitiated) { await task() }
      }
    }
  }

  /// Only use this method if you are working from Objc.
  /// Please use the async/await configure method when working from Swift.
  @objc public static func configure(
    apiKey: String,
    environment: String,
    region: String,
    isLogsEnable: Bool
  ) {

    guard let environment = Environment(environment: environment, region: region) else {
      fatalError("Wrong environment and/or region. Acceptable values for environment: dev, sandbox, production. Region: eu, us")
    }

    self.shared.setConfiguration(
      strategy: .apiKey(apiKey, environment),
      configuration: Configuration(),
      apiVersion: "v2"
    )
  }


  /// Identify your user to the Vital Mobile SDK with an external user identifier from your system.
  ///
  /// This is _external_ with respect to the SDK. From your perspective, this would be your _internal_ user identifier.
  ///
  /// If the identified external user is not what the SDK has last seen, or has last successfully signed-in:
  /// 1. The SDK calls your supplied `authenticate` closure.
  /// 2. Your closure obtains credentials **from your backend service** and returns an `AuthenticateRequest`.
  /// 3. The SDK performs the following actions:
  ///
  /// | SDK Signed-In User | The supplied Sign-In Token | Outcome |
  /// | ------ | ------ | ------ |
  /// | User A | User B | Sign out user A, then Sign in user B |
  /// | User A | User A | No-op |
  /// | None | User A | Sign In user A |
  ///
  /// Your `authenticate` closure can throw CancellationError to abort the identify operation.
  /// It should only fetch and return credentials. Calling `signOut()` from it is supported, either
  /// awaited directly, or from a `Task` created in it. A sign-out started any other way, e.g.,
  /// from `Task.detached` or a callback on another queue, waits for identification to finish, so
  /// the closure must not await it.
  /// Do not invoke or await `signIn` or `identifyExternalUser` from it: session operations are
  /// serialized, so awaiting a nested sign-in or identification would deadlock.
  ///
  /// JWT sessions are checked before skipping identification for the same external user.
  /// Missing or corrupt credentials cause sign-out (including Health SDK sync-state cleanup)
  /// before authentication. Sessions requiring reauthentication exchange a fresh token.
  ///
  /// Before first unlock, the JWT session cannot be verified. Identifying the same external user
  /// is then a no-op, and the session is verified once protected data becomes available.
  /// Identifying a different external user throws `VitalJWTAuthError.keychainInaccessible`,
  /// which means identification must be retried when protected data is available. It does not
  /// reset the session.
  ///
  /// You should identify at regular and signficant moments in your app user lifecycle to ensure that it stays in sync with
  /// the Vital Mobile SDK user state. For example:
  ///
  /// 1. Identify your user after you signed in a new user.
  /// 2. Identify your user again after you have reloaded user state from persistent storage (e.g. Keychain or UserDefaults) post app launch.
  ///
  /// You can query the current identified user through `VitalClient.identifiedExternalUser`.
  ///
  /// ## Notes on migrating from `signIn(withRawToken:configuration:)`
  ///
  /// `identifyExternalUser` preserves a usable session when the supplied Sign-In Token belongs
  /// to the already signed-in Vital User.
  ///
  /// Because of this behaviour, you can migrate by simply replacing `signIn(...)` with `identifyExternalUser(...)`.
  /// There is no precaution in SDK State — e.g., the Health SDK data sync state — being unintentionally reset.
  public static func identifyExternalUser(
    _ externalUserId: String,
    authenticate: @Sendable (_ externalUserId: String) async throws -> AuthenticateRequest
  ) async throws {

    // Make sure client has been setup & automaticConfiguration has been ran once
    let client = shared

    // Identification and cleanup cannot overlap, including cleanup scheduled by JWT invalidation.
    try await withSessionGate {
      try await client.identifyExternalUserWhileHoldingGate(externalUserId, authenticate: authenticate)
    }
  }

  private func identifyExternalUserWhileHoldingGate(
    _ externalUserId: String,
    authenticate: @Sendable (_ externalUserId: String) async throws -> AuthenticateRequest
  ) async throws {
    let client = self

    // Before first unlock, the JWT session cannot be verified. Startup params are readable,
    // and they are the install-scoped record of the identified user. If they name the same
    // external user, this is a no-op, as it was before session verification was introduced.
    // The session is verified when protected data becomes available.
    if try await isIdentifiedJWTUserWithInaccessibleKeychain(externalUserId) {
      VitalLogger.core.info("keychain inaccessible; same external user; skipped", source: "Identify")
      return
    }

    let session = try await client.reconcileJWTSession()

    let existingParams = Current.startupParamsStorage.get()

    VitalLogger.core.info("input=<\(externalUserId)> current=<\(existingParams?.externalUserId ?? "nil")>", source: "Identify")

    if existingParams?.externalUserId == externalUserId {
      switch existingParams?.authStrategy {
      case .apiKey?:
        return
      case .jwt?:
        if let snapshot = session, !snapshot.pendingReauthentication {
          return
        }
      case nil:
        break
      }
    }

    // Before first unlock, no session change can complete: a JWT sign-in cannot persist its
    // credentials. Fail before asking the app to authenticate, so it does not mint a sign-in
    // token that is thrown away. API-key identification is held back too, so that the outcome
    // does not depend on what the app's authenticate closure returns.
    guard Current.isProtectedDataAvailable() else {
      VitalLogger.core.info("protected data unavailable; authentication deferred", source: "Identify")
      throw VitalJWTAuthError.keychainInaccessible
    }

    let request = try await Self.withNestedSignOuts {
      try await authenticate(externalUserId)
    }
    // Authentication can suspend long enough for an outstanding refresh to invalidate the session.
    try await client.reconcileJWTSession()
    let authStrategy: ConfigurationStrategy
    let resolvedUserId: UUID

    switch request {
    case let .apiKey(key, userId, environment):
      VitalLogger.core.info("authenticating with API Key", source: "Identify")

      authStrategy = .apiKey(key, environment)
      resolvedUserId = UUID(uuidString: userId)!
      if let params = Current.startupParamsStorage.get() {
        switch params.authStrategy {
        case .jwt:
          try await client.signOutSession()
        case .apiKey:
          if params.userId != resolvedUserId || params.authStrategy.environment != environment {
            try await client.signOutSession()
          }
        }
      }
      client.setConfiguration(strategy: authStrategy, configuration: Configuration(), apiVersion: "v2")

    case let .signInToken(rawToken):
      VitalLogger.core.info("authenticating with Sign In Token", source: "Identify")

      try await client.signOutAPIKeySessionForJWTSignIn()

      let claims: VitalSignInTokenClaims

      do {
        claims = try await Self._privateSignIn(withRawToken: rawToken)

      } catch VitalJWTSignInError.alreadySignedIn {

        VitalLogger.core.info("signing out current user", source: "Identify")

        // Sign-out the current user, then sign-in again.
        try await client.signOutSession()

        claims = try await Self._privateSignIn(withRawToken: rawToken)
      }

      authStrategy = .jwt(claims.environment)
      resolvedUserId = UUID(uuidString: claims.userId)!
    }

    try Current.startupParamsStorage.set(
      SDKStartupParams(externalUserId: externalUserId, userId: resolvedUserId, authStrategy: authStrategy)
    )

    VitalLogger.core.info("identified external user \(externalUserId); user_id = \(resolvedUserId))", source: "Identify")

    client.statusDidChange.send(())
  }


  /// Sign-in the SDK with a User JWT — no API Key is needed.
  ///
  /// In this mode, your app requests a Vital Sign-In Token **through your backend service**, typically at the same time when
  /// your user sign-ins with your backend service. This allows your backend service to keep the API Key as a private secret.
  ///
  /// The environment and region is inferred from the User JWT. You need not specify them explicitly
  @available(*, deprecated, message:"Use `identify(_:authenticate:)`.")
  public static func signIn(
    withRawToken token: String,
    configuration: Configuration = .init()
  ) async throws {

    try await signInOutsideIdentify(withRawToken: token, configuration: configuration)
  }

  /// Sign-in for entry points other than `identifyExternalUser`, i.e., the deprecated
  /// `signIn(withRawToken:)` and `signInWithInviteCode`.
  ///
  /// Like `identifyExternalUser`, this holds the session gate, so that automatic invalidation
  /// cannot sign out the user between the Keychain write and the startup params write.
  @discardableResult
  internal static func signInOutsideIdentify(
    withRawToken token: String,
    configuration: Configuration = .init()
  ) async throws -> VitalSignInTokenClaims {

    // Make sure client has been setup & automaticConfiguration has been ran once
    let client = shared

    // Before first unlock, the sign-in cannot persist its credentials. Fail before exchanging
    // the token.
    guard Current.isProtectedDataAvailable() else {
      throw VitalJWTAuthError.keychainInaccessible
    }

    return try await withSessionGate {
      try await client.reconcileJWTSession()
      try await client.signOutAPIKeySessionForJWTSignIn()

      return try await Self._privateSignIn(withRawToken: token, configuration: configuration)
    }
  }

  @discardableResult
  internal static func _privateSignIn(
    withRawToken token: String,
    configuration: Configuration = .init()
  ) async throws -> VitalSignInTokenClaims {

    let signInToken = try VitalSignInToken.decode(from: token)
    let claims = try signInToken.unverifiedClaims()
    let jwtAuth = shared.jwtAuth

    try await jwtAuth.signIn(with: signInToken)

    // Startup params are the install-scoped record of the sign-in. Without them, the Keychain
    // record is discarded as an orphan by migration on the next launch.
    // `identifyExternalUser` overwrites them with the external user ID afterwards.
    let userId = UUID(uuidString: claims.userId)!

    // Keep the external user ID only if the SDK user is unchanged.
    var externalUserId: String? = nil
    if let existingParams = Current.startupParamsStorage.get(), existingParams.userId == userId {
      externalUserId = existingParams.externalUserId
    }

    try Current.startupParamsStorage.set(
      SDKStartupParams(
        externalUserId: externalUserId,
        userId: userId,
        authStrategy: .jwt(claims.environment)
      )
    )

    // Configure the SDK only if we have signed in successfully.
    self.shared.setConfiguration(
      strategy: .jwt(claims.environment),
      configuration: configuration,
      apiVersion: "v2"
    )

    return claims
  }

  /// Configure the SDK in the legacy API Key mode.
  ///
  /// API Key mode will continue to be supported. But users should plan to migrate to the User JWT mode.
  @available(*, deprecated, message:"Use `identify(_:authenticate:)`.")
  public static func configure(
    apiKey: String,
    environment: Environment,
    configuration: Configuration = .init()
  ) {

    self.shared.setConfiguration(
      strategy: .apiKey(apiKey, environment),
      configuration: configuration,
      apiVersion: "v2"
    )
  }

  // IMPORTANT: The synchronous `configure(3)` is the preferred version over this async one.
  //
  // The async overload is still kept here for source compatibility, because Swift always ignores
  // the non-async overload sharing the same method signature, even if the async version is
  // deprecated.
  @_disfavoredOverload
  public static func configure(
    apiKey: String,
    environment: Environment,
    configuration: Configuration = .init()
  ) async {

    self.shared.setConfiguration(
      strategy: .apiKey(apiKey, environment),
      configuration: configuration,
      apiVersion: "v2"
    )
  }

  public static var status: Status {
    // Make sure client has been initialized & automaticConfiguration has been ran once
    let client = Self.shared

    return computeStatus(client)
  }

  private static func computeStatus(_ client: VitalClient) -> Status {
    var status = Status()

    if client.configuration.value != nil {
      status.insert(.configured)
    }

    let params = Current.startupParamsStorage.get()
    switch params?.authStrategy {
    case .apiKey?:
      status.insert(.useApiKey)
      status.insert(.signedIn)
    case .jwt?:
      status.insert(.useSignInToken)
      if let params {
        do {
          if let snapshot = try client.jwtAuth.readSessionSnapshot(), snapshot.matches(params) {
            // A user pending reauthentication is still signed in.
            status.insert(.signedIn)
            if snapshot.pendingReauthentication {
              status.insert(.pendingReauthentication)
            }
          }
        } catch VitalJWTAuthError.keychainInaccessible {
          // Keychain is inaccessible (e.g., before first unlock). Startup params are the
          // install-scoped record of the sign-in, and the session is preserved.
          status.insert(.signedIn)
        } catch {
          // Other Keychain errors: the sign-in cannot be confirmed.
        }
      }
    case nil:
      break
    }

    return status
  }

  /// Changes every time the SDK signs out. Child SDKs compare it against the last sign-out they
  /// have cleaned up for, to catch up with sign-outs that happened before they were initialized.
  @_spi(VitalSDKInternals)
  public static var signOutEpoch: UUID? {
    Current.signOutEpochStorage.get()
  }

  public static var statusDidChange: AnyPublisher<Void, Never> {
    shared.statusDidChange.eraseToAnyPublisher()
  }

  public static var statuses: AsyncStream<VitalClient.Status> {
    AsyncStream<VitalClient.Status> { continuation in
      continuation.yield(VitalClient.status)

      let cancellable = statusDidChange.sink(
        receiveValue: { continuation.yield(VitalClient.status) }
      )
      continuation.onTermination = { _ in cancellable.cancel() }
    }
  }

  public static var currentUserId: String? {
    // Make sure client has been setup & automaticConfiguration has been ran once
    let client = shared
    guard let params = Current.startupParamsStorage.get() else { return nil }
    if case .jwt = params.authStrategy {
      do {
        guard let snapshot = try client.jwtAuth.readSessionSnapshot(), snapshot.matches(params) else { return nil }
      } catch VitalJWTAuthError.keychainInaccessible {
        // Keychain is inaccessible; the session is preserved.
      } catch {
        return nil
      }
    }
    return params.userId.uuidString
  }

  /// The last identified external user that is successfully processed by `identifyExternalUser`.
  ///
  /// This is `nil` if you have never used `identifyExternalUser`, or if you have signed out the user explicitly.
  public static var identifiedExternalUser: String? {
    // Make sure client has been setup & automaticConfiguration has been ran once
    _ = shared

    return Current.startupParamsStorage.get()?.externalUserId
  }

  @objc(automaticConfigurationWithCompletion:)
  public static func automaticConfiguration(completion: (() -> Void)? = nil) {
    defer {
      completion?()
    }

    let client = sharedNoAutoConfig

    // Already configured; skip automatic configuration.
    guard client.configuration.isNil() else {
      return
    }

    automaticConfigurationLock.lock()

    defer {
      automaticConfigurationLock.unlock()
    }

    // Check again; skip automatic configuration if configured.
    // Previous lock holder could have completed auto configuration.
    guard client.configuration.isNil() else {
      return
    }

    @discardableResult
    func evaluateParams() -> Bool {
      if let params = Current.startupParamsStorage.get() {
        VitalLogger.core.info("apply from startup params", source: "AutoConfig")

        client.setConfiguration(
          strategy: params.authStrategy,
          configuration: Configuration(),
          apiVersion: "v2"
        )
        if case .jwt = params.authStrategy {
          client.scheduleJWTSessionReconciliation()
        }
        return true
      } else {
        VitalLogger.core.info("no startup params", source: "AutoConfig")

        return false
      }
    }

    if evaluateParams() {
      return
    }

    func removeMigrationRetry() {
      NotificationCenter.default.removeObserver(
        self,
        name: UIApplication.protectedDataDidBecomeAvailableNotification,
        object: nil
      )
    }

    func migrate() throws {
      try migrateSecretsIfNeeded()
      evaluateParams()
    }

    do {
      try migrate()

    } catch VitalJWTAuthError.keychainInaccessible, VitalKeychainError.interactionNotAllowed {
      // Register the unlock retry only after an inaccessible read, so the common signed-out path
      // does not churn observers. Repeated attempts keep only one observer.
      removeMigrationRetry()
      NotificationCenter.default.addObserver(
        self,
        selector: #selector(protectedDataDidBecomeAvailable),
        name: UIApplication.protectedDataDidBecomeAvailableNotification,
        object: nil
      )

      // Protected data may have become available between the failed read and the registration.
      // Retry once, so that unlock cannot be missed.
      do {
        try migrate()
        removeMigrationRetry()

      } catch VitalJWTAuthError.keychainInaccessible, VitalKeychainError.interactionNotAllowed {
        VitalLogger.core.info("keychain inaccessible; scheduled retry on protectedDataDidBecomeAvailable", source: "AutoConfig")

      } catch let error {
        removeMigrationRetry()
        VitalLogger.core.error("unexpected: \(error)", source: "AutoConfig")
      }

    } catch let error {
      VitalLogger.core.error("unexpected: \(error)", source: "AutoConfig")
    }
  }

  @objc(protectedDataDidBecomeAvailableNotification:)
  private static func protectedDataDidBecomeAvailable(_ notification: Notification) {

    VitalLogger.core.info("protectedDataDidBecomeAvailable", source: "AutoConfig")
    NotificationCenter.default.removeObserver(
      self,
      name: UIApplication.protectedDataDidBecomeAvailableNotification,
      object: nil
    )
    // Remove the old observer first so another inaccessible read can register a new retry.
    VitalClient.automaticConfiguration()
  }

  private static func bind(_ client: VitalClient, jwtAuth: VitalJWTAuth) {
    // When JWT detects that a user has been deleted, automatically reset the SDK.
    jwtAuth.statusDidChange
      .sink { [weak client] reason in
        guard let client else { return }
        client.statusDidChange.send(())
        if reason == .userNoLongerValid {
          client.scheduleJWTSessionReconciliation()
        }
      }
      .store(in: &client.cancellables)

    // Log every Core SDK status change, including configuration, identify and sign-out.
    client.statusDidChange
      .sink { [weak client] _ in
        guard let client else { return }
        VitalLogger.core.info("updated: \(computeStatus(client))", source: "CoreStatus")
      }
      .store(in: &client.cancellables)

    NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)
      .sink { [weak client] _ in
        client?.statusDidChange.send(())
        client?.scheduleJWTSessionReconciliation()
      }
      .store(in: &client.cancellables)
  }

  private func scheduleJWTSessionReconciliation() {
    Task { [weak self] in
      guard let self else { return }
      do {
        try await Self.withSessionGate {
          guard Self.clientInitLock.withLock({ Self.client === self }) else { return }
          // Recheck after acquiring the gate: a newer JWT or API-key session may have
          // replaced the invalid session while this cleanup task was waiting.
          try await self.reconcileJWTSession()
        }
      } catch {
        VitalLogger.core.error("session reconciliation deferred: \(error)", source: "SignOut")
      }
    }
  }

  init(
    configuration: ProtectedBox<VitalCoreConfiguration> = .init(),
    storage: VitalCoreStorage = .init(storage: .live),
    jwtAuth: VitalJWTAuth = .live
  ) {
    self.configuration = configuration
    self.storage = storage
    self.jwtAuth = jwtAuth
    
    super.init()
    Self.bind(self, jwtAuth: jwtAuth)
  }

  /// **Synchronously** set the configuration and kick off the side effects.
  ///
  /// - important: This cannot not be `async` due to background observer registration
  /// timing requirement by HealthKit in VitalHealthKit. Instead, spawn async tasks if necessary,
  func setConfiguration(
    strategy: ConfigurationStrategy,
    configuration: Configuration,
    apiVersion: String,
    updateAPIClientConfiguration: (inout APIClient.Configuration) -> Void = { _ in }
  ) {
    
    VitalLogger.core.info("VitalClient setup for environment \(String(describing: strategy.environment))")

    let authStrategy: VitalClientAuthStrategy
    let actualEnvironment: Environment

#if DEBUG
    if configuration.localDebug {
      actualEnvironment = .local(strategy.environment.region)
    } else {
      actualEnvironment = strategy.environment
    }
#else
    actualEnvironment = strategy.environment
#endif

    switch strategy {
    case let .apiKey(key, _):
      authStrategy = .apiKey(key)

    case .jwt:
      authStrategy = .jwt(jwtAuth)
    }

    let apiClientDelegate = VitalClientDelegate(
      environment: actualEnvironment,
      authStrategy: authStrategy
    )

    let apiClient = makeClient(environment: actualEnvironment, delegate: apiClientDelegate)
    
    let coreConfiguration = VitalCoreConfiguration(
      apiVersion: apiVersion,
      apiClient: apiClient,
      environment: actualEnvironment,
      authStrategy: strategy
    )
    
    self.configuration.set(value: coreConfiguration)
    statusDidChange.send(())
  }

  private static func _legacySetUserId(_ newUserId: UUID) async {
    guard let config = shared.configuration.value else {
      fatalError("You must first call configure(...) on the SDK before calling setUserId(_:).")
    }

    guard case let .apiKey(apiKey, environment) = config.authStrategy else {
      fatalError("Calling setUserId(_:) is unneessary if you are using the Sign-In Token scheme.")
    }

    try? await identifyExternalUser(
      "legacySetUserId:\(newUserId)",
      authenticate: { _ in
        return .apiKey(key: apiKey, userId: newUserId.uuidString, environment)
      }
    )
  }

  @available(*, deprecated, message:"Use `identifyExternalUser(_:authenticate:)`.")
  @objc(setUserId:) public static func objc_setUserId(_ newUserId: UUID) {
    Task(priority: .high) {
      await _legacySetUserId(newUserId)
    }
  }

  @available(*, deprecated, message:"Use `identifyExternalUser(_:authenticate:)`.")
  @nonobjc public static func setUserId(_ newUserId: UUID) async {
    await _legacySetUserId(newUserId)
  }
  
  public func isUserConnected(to provider: Provider.Slug) async throws -> Bool {
    let userId = try await getUserId()
    let storage = self.storage
    
    guard storage.isConnectedSourceStored(for: userId, with: provider) == false else {
      return true
    }
    
    let connectedSources: [UserConnection] = try await self.user.userConnections()
    return connectedSources.contains { $0.slug == provider }
  }
  
  @_spi(VitalSDKInternals)
  public func checkConnectedSource(
    for provider: Provider.Slug,
    grantedPermissions: [String]?
  ) async throws {
    let userId = try await getUserId()
    try await self.link.createConnectedSource(userId, provider: provider, grantedPermissions: grantedPermissions)

    let storage = self.storage
    storage.storeConnectedSource(for: userId, with: provider)
  }

  public func signOut() async {
    // Explicit sign-out must finish even when its caller has been cancelled.
    // `Task.init` inherits task-local values, so a sign-out from inside the `identifyExternalUser`
    // authenticate closure is still recognized as nested.
    await Task {
      do {
        // The user asked to sign out: a Keychain record that cannot be deleted right now must not
        // keep them signed in. It is left disowned, and discarded by migration once readable.
        if let scope = Self.nestedSignOutScope, try await scope.enter() {
          // Identification holds the gate, and waits for this sign-out before it continues.
          // Acquiring the gate here would deadlock.
          defer { scope.exit() }
          try await signOutSession(requireCredentialDeletion: false)
        } else {
          try await Self.withSessionGate {
            try await self.signOutSession(requireCredentialDeletion: false)
          }
        }
      } catch {
        VitalLogger.core.error("sign-out failed: \(error)", source: "SignOut")
      }
    }.value
  }

  /// Sign-outs started while the `identifyExternalUser` authenticate closure runs.
  ///
  /// Identification holds the session gate throughout, so these sign-outs cannot acquire it.
  /// Instead, they run while the scope is open, one at a time. When the closure returns,
  /// identification closes the scope, and waits for them before it continues. A sign-out started
  /// after that, e.g., by a task spawned in the closure but not awaited, acquires the gate normally.
  private final class NestedSignOutScope: @unchecked Sendable {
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

  @TaskLocal private static var nestedSignOutScope: NestedSignOutScope?

  /// Runs the app's authenticate closure, admitting `signOut()` calls made from it.
  private static func withNestedSignOuts<T>(_ body: () async throws -> T) async throws -> T {
    let scope = NestedSignOutScope()

    let result: Result<T, any Swift.Error>

    do {
      let value = try await $nestedSignOutScope.withValue(scope) {
        try await body()
      }
      result = .success(value)
    } catch let error {
      result = .failure(error)
    }

    await scope.close()

    return try result.get()
  }

  /// Serializes session operations: identification, sign-in, sign-out and JWT reconciliation.
  private static func withSessionGate<T>(_ body: () async throws -> T) async throws -> T {
    try await sessionParkingLot.semaphore.acquire()
    defer { sessionParkingLot.semaphore.release() }

    return try await body()
  }

  /// Whether `externalUserId` is the identified JWT user, and the Keychain cannot be read.
  ///
  /// Only an inaccessible read counts: a broken record that fails to be deleted during cleanup
  /// also reports `keychainInaccessible`, but it must not be skipped.
  private func isIdentifiedJWTUserWithInaccessibleKeychain(_ externalUserId: String) async throws -> Bool {
    guard
      let params = Current.startupParamsStorage.get(),
      params.externalUserId == externalUserId,
      case .jwt = params.authStrategy
    else {
      return false
    }

    do {
      // Read-only: undecodable records are reported as missing, without cleanup.
      _ = try await jwtAuth.sessionSnapshot(notifyInvalidation: false)
      return false

    } catch VitalJWTAuthError.keychainInaccessible {
      return true
    }
  }

  /// Called only while holding the session gate. An inaccessible Keychain is not a broken session.
  @discardableResult
  private func reconcileJWTSession() async throws -> VitalJWTAuthSessionSnapshot? {
    guard let params = Current.startupParamsStorage.get(), case .jwt = params.authStrategy else {
      return nil
    }
    // Reconciliation owns cleanup; reading a broken record must not enqueue another reset.
    if let snapshot = try await jwtAuth.sessionSnapshot(notifyInvalidation: false), snapshot.matches(params) {
      return snapshot
    }
    try await signOutSession()
    return nil
  }

  /// - parameter requireCredentialDeletion: When `true`, a failure to delete the JWT credentials
  ///   aborts the sign-out, preserving the session for a later retry. When `false`, the sign-out
  ///   proceeds, and the undeleted record is left for migration to discard as an orphan.
  /// Called only while holding the session gate, before a JWT sign-in.
  ///
  /// An API-key session must be signed out before switching to JWT. Check that the Keychain is
  /// accessible first: before first unlock, the JWT sign-in cannot persist its credentials, and
  /// the caller must keep its working API-key session rather than end up with no session at all.
  ///
  /// The check is reliable, because Keychain items are `accessibleAfterFirstUnlock`: once
  /// readable, they stay accessible until the device reboots.
  fileprivate func signOutAPIKeySessionForJWTSignIn() async throws {
    guard case .apiKey? = Current.startupParamsStorage.get()?.authStrategy else {
      return
    }

    _ = try await jwtAuth.sessionSnapshot(notifyInvalidation: false)

    try await signOutSession()
  }

  private func signOutSession(requireCredentialDeletion: Bool = true) async throws {
    VitalLogger.core.info("begin", source: "SignOut")
    defer {
      VitalLogger.core.info("end", source: "SignOut")
    }

    // Invalidate credentials before awaiting child cleanup, so status cannot report a usable
    // JWT session and in-flight refresh responses cannot restore its credentials.
    do {
      try await self.jwtAuth.signOut(abandonOnFailure: !requireCredentialDeletion)
    } catch {
      // API-key sessions have no dependency on Keychain availability.
      if case .apiKey? = Current.startupParamsStorage.get()?.authStrategy {
        // Proceed.
      } else if !requireCredentialDeletion {
        VitalLogger.core.error("credentials not deleted; proceeding: \(error)", source: "SignOut")
      } else {
        throw error
      }
    }

    // Record the sign-out before child cleanup. A child SDK that misses it (e.g., not yet
    // initialized, or interrupted) catches up when it next binds to the Core SDK.
    do {
      try Current.signOutEpochStorage.set(UUID())
    } catch let error {
      VitalLogger.core.error("failed to record sign-out epoch: \(error)", source: "SignOut")
    }

    // Keep startup metadata until cleanup finishes so an interrupted reset can resume on launch.
    await runSignoutTasks(pre: true)

    // Then we clear the storage and persistent user session.
    self.storage.clean()
    try Current.startupParamsStorage.set(nil)

    // Legacy Health SDK configuration, if not migrated yet. The Health SDK now stores its
    // configuration in Gist Storage, and clears it in its own sign-out task.
    Current.secureStorage.clean(key: health_secureStorageKey)

    self.configuration.clean()

    statusDidChange.send(())
    
    await runSignoutTasks(pre: false)
  }

  internal func getUserId() async throws -> String {
    guard let params = Current.startupParamsStorage.get() else {
      throw VitalClient.Error.notConfigured
    }
    if case .jwt = params.authStrategy {
      guard let snapshot = try await jwtAuth.sessionSnapshot() else {
        throw await jwtAuth.missingRecordError()
      }
      guard snapshot.matches(params) else {
        throw VitalJWTAuthError.notSignedIn
      }
    }
    return params.userId.uuidString
  }
}

extension VitalClient {
  @_spi(VitalTesting) public static func forceRefreshToken() async throws {
    guard Self.status.contains(.useSignInToken) else {
      VitalLogger.core.error("trying to force refresh token w/o active JWT sign-in")
      return
    }

    try await shared.jwtAuth.refreshToken()
  }
}

public extension VitalClient {
  struct Configuration: Equatable, Codable {
    public var logsEnable: Bool
    public var localDebug: Bool

    public init(
      logsEnable: Bool = false,
      localDebug: Bool = false
    ) {
      self.logsEnable = logsEnable
      self.localDebug = localDebug
    }

    public init(from decoder: Decoder) throws {
      let container = try decoder.container(keyedBy: Self.CodingKeys.self)
      self.logsEnable = try container.decodeIfPresent(Bool.self, forKey: .logsEnable) ?? false
      self.localDebug = try container.decodeIfPresent(Bool.self, forKey: .localDebug) ?? false
    }
  }

  enum AuthMode: String, Codable {
    case apiKey
    case userJwt
  }

  struct Status: OptionSet, CustomStringConvertible {
    /// The SDK has been configured, either through `VitalClient.Type.configure` for the first time,
    /// or through `VitalClient.Type.automaticConfiguration()` where the last auto-saved
    /// configuration has been restored.
    public static let configured = Status(rawValue: 1)

    /// The SDK has an active sign-in. For JWT sign-ins, the credentials must belong to the signed-in user.
    /// A user pending reauthentication is still signed in, with `pendingReauthentication` also set.
    /// Temporary Keychain inaccessibility (e.g., before first unlock) keeps this flag.
    public static let signedIn = Status(rawValue: 1 << 1)

    /// The active sign-in was done through an explicitly set target User ID, paired with a Vital API Key.
    /// (through `VitalClient.Type.setUserId(_:)`)
    ///
    /// Not recommended for production apps.
    public static let useApiKey = Status(rawValue: 1 << 2)

    /// The active sign-in is done through a Vital Sign-In Token via `VitalClient.Type.signIn`.
    public static let useSignInToken = Status(rawValue: 1 << 3)

    /// A Vital Sign-In Token sign-in session that is currently on hold, requiring re-authentication using
    /// a new Vital Sign-In Token issued for the same user.
    ///
    /// This generally should not happen, as Vital's identity broker guarantees only to revoke auth
    /// refresh tokens when a user is explicitly deleted, disabled or have their tokens explicitly
    /// revoked.
    public static let pendingReauthentication = Status(rawValue: 1 << 4)

    public let rawValue: Int

    public var description: String {
      var texts: [String] = []
      if self.contains(.configured) {
        texts.append("configured")
      }
      if self.contains(.signedIn) {
        texts.append("signedIn")
      }
      if self.contains(.useApiKey) {
        texts.append("useApiKey")
      }
      if self.contains(.useSignInToken) {
        texts.append("useSignInToken")
      }
      if self.contains(.pendingReauthentication) {
        texts.append("pendingReauthentication")
      }

      if texts.isEmpty {
        return "<not configured>"
      } else {
        return texts.joined(separator: ",")
      }
    }

    public init(rawValue: Int) {
      self.rawValue = rawValue
    }
  }
}

extension VitalClient {
  public enum Error: Swift.Error {
    case notConfigured
    case notSignedIn
  }
}
