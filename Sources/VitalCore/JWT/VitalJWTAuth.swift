import Foundation
import Combine

public enum VitalJWTSignInError: Error, Hashable {
  case alreadySignedIn
  case invalidSignInToken
}

public enum VitalJWTAuthError: Error, Hashable {
  /// There is no active SDK sign-in.
  case notSignedIn

  /// The user is no longer valid, and the SDK has been reset automatically.
  case invalidUser

  /// The refresh token is invalid, and the user must be signed in again with a new Vital Sign-In Token.
  case needsReauthentication

  /// Keychain credentials are temporarily inaccessible. Retry when protected data is available.
  /// This error does not sign out or reset the session.
  case keychainInaccessible
}

internal struct VitalJWTAuthUserContext {
  let userId: String
  let teamId: String
}

internal struct VitalJWTAuthNeedsRefresh: Error {}

internal enum VitalJWTAuthChangeReason {
  case signingOut
  case signedIn
  case userNoLongerValid
  case update
}

internal actor VitalJWTAuth {
  internal static let live = VitalJWTAuth()
  private static let keychainKey = "vital_jwt_auth"

  private let session: URLSession

  private let parkingLot = ParkingLot()
  private var revision = UUID()

  /// Whether the current Keychain record was written by this process. Such a record is never an
  /// orphan from a previous installation, even before startup params have been written for it.
  private nonisolated let authoredRecord = ProtectedFlag()

  /// Serializes record writes with the adopt-or-discard decision of legacy migration, so a record
  /// cannot be authored between migration deciding it is an orphan and deleting it.
  private nonisolated let writeLock = NSLock()

  /// In-memory copy of the Keychain record after the first successful read. The Keychain item has
  /// no access group, so only this process can write it, and every write goes through this type.
  private nonisolated let cache = RecordCache()

  /// Whether this process has deleted the record on purpose. A missing record is then expected
  /// (e.g., in-flight work during sign-out), and must not be reported as an invalidated session.
  private var deletedRecord = false

  // Moments where it would materially affect `VitalClient.Type.status`.
  internal nonisolated let statusDidChange = PassthroughSubject<VitalJWTAuthChangeReason, Never>()

  init(
    session: URLSession = URLSession(configuration: .ephemeral)
  ) {
    self.session = session
  }

  func signIn(with signInToken: VitalSignInToken) async throws {
    var record = try getRecord()
    let claims = try signInToken.unverifiedClaims()

    if record != nil, !authoredRecord.value, Current.startupParamsStorage.get() == nil {
      // An orphan (e.g., left by a sign-out that could not delete it) must not be adopted as a
      // sign-in without a token exchange. The exchange overwrites it.
      VitalLogger.core.info("ignoring orphaned record; will exchange", source: "VitalJWTAuth")
      record = nil
    }

    if let recordSnapshot = record?.snapshot {
      if isSameUser(claims, recordSnapshot) {
        if !recordSnapshot.pendingReauthentication {
          // No recorded need for reauthentication
          // Early exit gracefully.
          VitalLogger.core.info("re-signing-in current user; skipping exchange", source: "VitalJWTAuth")
          return
        }

        VitalLogger.core.info("re-signing-in current user; will re-exchange", source: "VitalJWTAuth")

      } else {
        VitalLogger.core.info("already signed in as \(recordSnapshot.userId); token belongs to \(claims.userId)", source: "VitalJWTAuth")

        // Not the same user.
        throw VitalJWTSignInError.alreadySignedIn
      }
    }

    var request = URLRequest(url: claims.environment.tokenEndpoint)
    request.httpMethod = "POST"
    request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    request.httpBody = xWwwformUrlEncoded(
      from: [
        "grant_type": "urn:ietf:params:oauth:grant-type:token-exchange",
        "subject_token_type": "urn:junction:sign-in-token",
        "subject_token": signInToken.userToken
      ]
    )

    let revision = self.revision
    let (data, response) = try await session.data(for: request)
    guard revision == self.revision else { throw CancellationError() }
    let httpResponse = response as! HTTPURLResponse

    switch httpResponse.statusCode {
    case 200 ... 299:
      let decoder = JSONDecoder()
      let exchangeResponse = try decoder.decode(JunctionTokenResponse.self, from: data)

      let record = VitalJWTAuthRecord(
        environment: claims.environment,
        userId: claims.userId,
        teamId: claims.teamId,
        gcipTenantId: claims.gcipTenantId,
        publicApiKey: signInToken.publicKey,
        accessToken: exchangeResponse.accessToken,
        refreshToken: exchangeResponse.refreshToken,
        expiry: Date().addingTimeInterval(Double(exchangeResponse.expiresIn) ?? 3600)
     )

      try setRecord(record, reason: .signedIn)

      VitalLogger.core.info("sign-in success; expiresIn = \(exchangeResponse.expiresIn)")

    default:
      if
        (400...499).contains(httpResponse.statusCode),
        let response = try? JSONDecoder().decode(JunctionTokenErrorResponse.self, from: data)
      {
        if response.detail.errorType == .invalidToken {
          VitalLogger.core.info("sign-in failed (401)")
          throw VitalJWTSignInError.invalidSignInToken
        }
      }

      VitalLogger.core.info("sign-in failed (\(httpResponse.statusCode)); data = \(String(data: data, encoding: .utf8) ?? "<nil>")")
      throw NetworkError(response: httpResponse, data: data)
    }
  }

  /// - parameter abandonOnFailure: When `true`, a record that fails to delete is abandoned: this
  ///   process no longer uses it, and migration discards it as an orphan once it is readable.
  func signOut(abandonOnFailure: Bool = false) async throws {
    do {
      try setRecord(nil, reason: .signingOut)
    } catch let error {
      if abandonOnFailure {
        deletedRecord = true
      }
      throw error
    }
  }

  /// If the action encounters 401 Unauthorized, throw `VitalJWTAuthNeedsRefresh` to initiate
  /// the token refresh flow.
  func withAccessToken<Result>(action: (String) async throws -> Result) async throws -> Result {
    /// When token refresh flow is ongoing, the ParkingLot is enabled and the call will suspend
    /// until the flow completes.
    /// Otherwise, the call will return immediately when the ParkingLot is disabled.
    try await parkingLot.parkIfNeeded()

    guard let record = try getRecord() else {
      throw missingRecordError()
    }

    guard !record.pendingReauthentication else {
      throw VitalJWTAuthError.needsReauthentication
    }

    do {
      guard !record.isExpired() else {
        throw VitalJWTAuthNeedsRefresh()
      }

      return try await action(record.accessToken)

    } catch is VitalJWTAuthNeedsRefresh {
      // Try to start refresh
      try await refreshToken()

      // Retry
      return try await withAccessToken(action: action)
    }
  }

  /// Start a token refresh flow, or wait for the started flow to complete.
  func refreshToken() async throws {
    try await withTaskCancellationHandler {
      try Task.checkCancellation()

      guard parkingLot.tryTo(.enable) else {
        // Another task has started the refresh flow.
        // Join the ParkingLot to wait for the token refresh completion.
        try await parkingLot.parkIfNeeded()
        return
      }

      defer { _ = parkingLot.tryTo(.disable) }

      guard let record = try getRecord() else {
        throw missingRecordError()
      }

      if record.pendingReauthentication {
        throw VitalJWTAuthError.needsReauthentication
      }

      var request = URLRequest(url: record.environment.tokenEndpoint)

      request.httpMethod = "POST"
      request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
      request.httpBody = xWwwformUrlEncoded(
        from: ["grant_type": "refresh_token", "refresh_token": record.refreshToken]
      )

      let revision = self.revision
      let (data, response) = try await session.data(for: request)
      // A response for a signed-out session must not restore or invalidate its replacement.
      guard revision == self.revision else { throw CancellationError() }
      let httpResponse = response as! HTTPURLResponse

      switch httpResponse.statusCode {
      case 200 ... 299:
        let decoder = JSONDecoder()
        let refreshResponse = try decoder.decode(JunctionTokenResponse.self, from: data)

        var newRecord = record
        newRecord.refreshToken = refreshResponse.refreshToken
        newRecord.accessToken = refreshResponse.accessToken
        newRecord.expiry = Date().addingTimeInterval(Double(refreshResponse.expiresIn))

        try setRecord(newRecord, reason: .update)
        VitalLogger.core.info("refresh success; expiresIn = \(refreshResponse.expiresIn)")

      default:
        if
          (400...499).contains(httpResponse.statusCode),
          let response = try? JSONDecoder().decode(JunctionTokenErrorResponse.self, from: data)
        {
          if response.detail.errorType == .invalidToken {
            try setRecord(nil, reason: .userNoLongerValid)
            throw VitalJWTAuthError.invalidUser
          }

          if response.detail.errorType == .reauthenticationRequired {
            var record = record
            record.pendingReauthentication = true
            try setRecord(record, reason: .update)

            throw VitalJWTAuthError.needsReauthentication
          }
        }

        VitalLogger.core.info("refresh failed (\(httpResponse.statusCode)); data = \(String(data: data, encoding: .utf8) ?? "<nil>")")
        throw NetworkError(response: httpResponse, data: data)
      }

    } onCancel: {
      _ = parkingLot.tryTo(.disable)
    }
  }

  /// Reads metadata directly from the canonical credentials without mutating the session.
  /// Temporary Keychain inaccessibility propagates so legacy migration can retry after unlock.
  nonisolated func readSessionSnapshot() throws -> VitalJWTAuthSessionSnapshot? {
    do {
      return try readRecord()?.snapshot
    } catch is DecodingError {
      return nil
    }
  }

  /// The error for work that finds no record. If this process deleted it on purpose, the SDK is
  /// being reset by sign-out, and in-flight work fails expectedly with `notConfigured`.
  func missingRecordError() -> any Error {
    deletedRecord ? VitalClient.Error.notConfigured : VitalJWTAuthError.notSignedIn
  }

  /// Legacy migration: returns the session of the Keychain record if it may be adopted as a sign-in,
  /// or discards it as an orphan and returns `nil`.
  ///
  /// Keychain items survive app uninstallation, but gist files do not. A record may only be adopted
  /// if it was written by this process (e.g., a sign-in whose startup params are not yet written),
  /// or if the legacy gist from the same installation vouches for it. Otherwise, it is a leftover
  /// from a previous installation, or from a sign-out that could not delete it.
  ///
  /// The decision and the deletion are atomic with respect to record writes.
  nonisolated func resolveRecordForMigration() throws -> VitalJWTAuthSessionSnapshot? {
    try writeLock.withLock {
      guard let snapshot = try readSessionSnapshot() else { return nil }

      if authoredRecord.value || Current.legacyJWTGistStorage.get()?.matches(snapshot) == true {
        return snapshot
      }

      VitalLogger.core.error("JWT Keychain record has no matching legacy gist; app reinstalled? Keychain record cleared", source: "VitalJWTAuth")
      do {
        try Current.secureStorage.remove(key: Self.keychainKey)
        cache.store(nil)
        return nil
      } catch VitalKeychainError.interactionNotAllowed {
        cache.invalidate()
        throw VitalJWTAuthError.keychainInaccessible
      } catch let error {
        cache.invalidate()
        throw error
      }
    }
  }

  func sessionSnapshot(notifyInvalidation: Bool = true) throws -> VitalJWTAuthSessionSnapshot? {
    try getRecord(notifyInvalidation: notifyInvalidation)?.snapshot
  }

  /// Inaccessible or undecodable reads are not cached, so they are retried on the next read.
  private nonisolated func readRecord() throws -> VitalJWTAuthRecord? {
    try cache.read {
      do {
        return try Current.secureStorage.get(key: Self.keychainKey)
      } catch VitalKeychainError.interactionNotAllowed {
        throw VitalJWTAuthError.keychainInaccessible
      }
    }
  }

  private func getRecord(notifyInvalidation: Bool = true) throws -> VitalJWTAuthRecord? {
    // Deleted or abandoned by this process. Only a new sign-in writes a usable record again.
    if deletedRecord {
      return nil
    }

    do {
      let record = try readRecord()
      if notifyInvalidation, record == nil, !deletedRecord, case .jwt? = Current.startupParamsStorage.get()?.authStrategy {
        statusDidChange.send(.userNoLongerValid)
      }
      return record
    } catch is DecodingError {
      VitalLogger.core.error("auto signout: failed to decode keychain auth record", source: "VitalJWTAuth")
      if notifyInvalidation {
        try setRecord(nil, reason: .userNoLongerValid)
      }
      return nil
    }
  }

  private func setRecord(_ record: VitalJWTAuthRecord?, reason: VitalJWTAuthChangeReason) throws {
    // No in-flight request may restore an earlier record after an attempted transition.
    revision = UUID()

    try writeLock.withLock {
      // The legacy gist from SDK versions before startup params vouches for the record during
      // migration. Any write supersedes it; a stale one could revive an undeleted, signed-out record.
      if Current.legacyJWTGistStorage.get() != nil {
        try? Current.legacyJWTGistStorage.set(nil)
      }

      let wasAuthored = authoredRecord.value
      do {
        if let record = record {
          // Own first: migration must never see this record as an orphan.
          authoredRecord.value = true
          try Current.secureStorage.set(value: record, key: Self.keychainKey)
          cache.store(record)
          deletedRecord = false
        } else {
          // Disown first: a record that fails to delete must be treated as an orphan.
          authoredRecord.value = false
          try Current.secureStorage.remove(key: Self.keychainKey)
          cache.store(nil)
          deletedRecord = true
        }
      } catch let error {
        if record != nil {
          // The previous record, if any, is unchanged.
          authoredRecord.value = wasAuthored
        }
        // The Keychain state is unknown after a failed write; read it again next time.
        cache.invalidate()
        if case VitalKeychainError.interactionNotAllowed = error {
          throw VitalJWTAuthError.keychainInaccessible
        }
        throw error
      }
    }

    statusDidChange.send(reason)
  }

}

/// A transient, non-secret snapshot of the canonical Keychain record. Never persisted separately.
internal struct VitalJWTAuthSessionSnapshot: Equatable {
  let environment: Environment
  let userId: String
  let teamId: String
  var pendingReauthentication: Bool = false

  func matches(_ params: SDKStartupParams) -> Bool {
    UUID(uuidString: userId) == params.userId && environment == params.authStrategy.environment
  }
}

/// A `VitalJWTAuthRecord` records the current signed-in Vital SDK user.
/// This is stored as a Keychain item.
private struct VitalJWTAuthRecord: Codable {
  let environment: Environment
  let userId: String
  let teamId: String
  let gcipTenantId: String
  let publicApiKey: String
  var accessToken: String
  var refreshToken: String
  var expiry: Date
  var pendingReauthentication = false

  var snapshot: VitalJWTAuthSessionSnapshot {
    VitalJWTAuthSessionSnapshot(
      environment: environment,
      userId: userId,
      teamId: teamId,
      pendingReauthentication: pendingReauthentication
    )
  }

  func isExpired(now: Date = Date()) -> Bool {
    expiry <= now
  }
}

private struct JunctionTokenResponse: Decodable {
  let expiresIn: Int
  let refreshToken: String
  let accessToken: String

  enum CodingKeys: String, CodingKey {
    case expiresIn = "expires_in"
    case refreshToken = "refresh_token"
    case accessToken = "access_token"
  }
}

private struct JunctionTokenErrorResponse: Decodable {
  let detail: JunctionTokenError
}

private struct JunctionTokenError: Decodable {
  let errorType: ErrorType

  enum CodingKeys: String, CodingKey {
    case errorType = "error_type"
  }

  struct ErrorType: RawRepresentable, Decodable {
    static let invalidToken = ErrorType(rawValue: "invalid_token")
    static let reauthenticationRequired = ErrorType(rawValue: "reauthentication_required")

    let rawValue: String

    init(rawValue: RawValue) {
      self.rawValue = rawValue
    }
  }
}

internal struct VitalSignInToken: Hashable, Decodable {
  let publicKey: String
  let userToken: String

  init(publicKey: String, userToken: String) {
    self.publicKey = publicKey
    self.userToken = userToken
  }

  enum CodingKeys: String, CodingKey {
    case publicKey = "public_key"
    case userToken = "user_token"
  }

  static func decode(from token: String) throws -> VitalSignInToken {
    guard let unwrappedData = Data(base64Encoded: token) else {
      throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "token is not valid base64 blob"))
    }
    return try JSONDecoder().decode(VitalSignInToken.self, from: unwrappedData)
  }

  func unverifiedClaims() throws -> VitalSignInTokenClaims {
    let components = userToken.split(separator: ".")
    guard components.count == 3 else {
      throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "malformed JWT [0]"))
    }

    guard
      let rawHeader = Data(base64Encoded: padBase64(components[0])),
      let rawClaims = Data(base64Encoded: padBase64(components[1]))
    else {
      throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "malformed JWT [1]"))
    }

    let decoder = JSONDecoder()
    let headers = try decoder.decode([String: String].self, from: rawHeader)

    guard headers["alg"] == "RS256" && headers["typ"] == "JWT" else {
      throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "malformed JWT [2]"))
    }

    return try decoder.decode(VitalSignInTokenClaims.self, from: rawClaims)
  }
}

private func padBase64(_ string: any StringProtocol) -> String {
  let pad = string.count % 4

  if pad == 0 {
    return String(string)
  } else {
    return string + String(repeating: "=", count: 4 - pad)
  }
}

internal struct VitalSignInTokenClaims: Decodable {
  let userId: String
  let teamId: String
  let gcipTenantId: String
  let environment: Environment

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.userId = try container.decode(String.self, forKey: .userId)
    self.gcipTenantId = try container.decode(String.self, forKey: .gcipTenantId)
    let innerClaims = try container.decode(InnerClaims.self, forKey: .claims)
    self.teamId = innerClaims.vital_team_id

    let issuer = try container.decode(String.self, forKey: .issuer)

    // e.g. id-signer-{env}-{region}@vital-id-{env}-{region}.iam.gserviceaccount.com
    let matches = try NSRegularExpression(pattern: "^id-signer-([a-z]+)-([a-z]+)@vital-id-[a-z]+-[a-z]+.iam.gserviceaccount.com$")
    guard
      let result = matches.firstMatch(in: issuer, range: NSRange(issuer.startIndex ..< issuer.endIndex, in: issuer)),
      let environmentRange = Range(result.range(at: 1), in: issuer),
      let regionRange = Range(result.range(at: 2), in: issuer),
      let environment = Environment(
        environment: String(issuer[environmentRange]),
        region: String(issuer[regionRange])
      )
    else {
      throw DecodingError.dataCorrupted(.init(codingPath: [CodingKeys.issuer], debugDescription: "invalid issuer"))
    }

    self.environment = environment
  }

  private struct InnerClaims: Decodable {
    let vital_team_id: String
  }

  private enum CodingKeys: String, CodingKey {
    case issuer = "iss"
    case userId = "uid"
    case claims = "claims"
    case gcipTenantId = "tenant_id"
  }
}

/// A parking lot that holds waiting callers for token refresh flow to complete.
@_spi(VitalSDKInternals)
public final class ParkingLot: @unchecked Sendable {
  enum State: Sendable {
    case mustPark([UUID: UnsafeContinuation<Void, any Error>] = [:])
    case disabled
  }

  public enum Action {
    case enable
    case disable
  }

  public var semaphore: SemaphoreView {
    SemaphoreView(wrapped: self)
  }

  private var state: State = .disabled
  private var lock = NSLock()

  public init() {}

  public func tryTo(_ action: Action) -> Bool {
    let (callersToRelease, hasTransitioned): ([UnsafeContinuation<Void, any Error>], Bool) = lock.withLock {
      switch (self.state, action) {
      case (.disabled, .enable):
        self.state = .mustPark()
        return ([], true)

      case (let .mustPark(parked), .disable):
        self.state = .disabled
        return (Array(parked.values), true)

      case (.mustPark, .enable), (.disabled, .disable):
        return ([], false)
      }
    }

    if !callersToRelease.isEmpty {
      for continuation in callersToRelease {
        continuation.resume()
      }
    }

    return hasTransitioned
  }

  public func parkIfNeeded() async throws {
    let ticket = UUID()

    return try await withTaskCancellationHandler {
      try Task.checkCancellation()

      return try await withUnsafeThrowingContinuation { continuation in
        let mustPark = lock.withLock {
          switch self.state {
          case let .mustPark(parked):
            var parked = parked
            parked[ticket] = continuation
            self.state = .mustPark(parked)
            return true

          case .disabled:
            return false
          }
        }

        if mustPark == false {
          continuation.resume()
        }
      }

    } onCancel: {
      let continuation = lock.withLock {
        switch self.state {
        case let .mustPark(parked):
          var parked = parked
          let continuation = parked.removeValue(forKey: ticket)
          self.state = .mustPark(parked)
          return continuation
        case .disabled:
          return nil
        }
      }

      continuation?.resume(throwing: CancellationError())
    }
  }

  public struct SemaphoreView: @unchecked Sendable {
    let wrapped: ParkingLot

    init(wrapped: ParkingLot) {
      self.wrapped = wrapped
    }

    public func acquire() async throws {
      repeat {
        try Task.checkCancellation()

        if wrapped.tryTo(.enable) {
          return
        } else {
          try await wrapped.parkIfNeeded()
        }
      } while true
    }

    public func release() {
      let success = wrapped.tryTo(.disable)
      precondition(success, "Failed to release a ParkingLot semaphore")
    }
  }
}


private func isSameUser(_ claims: VitalSignInTokenClaims, _ snapshot: VitalJWTAuthSessionSnapshot) -> Bool {
  return claims.teamId == snapshot.teamId && claims.userId == snapshot.userId && claims.environment == snapshot.environment
}

private func xWwwformUrlEncoded(from pairs: [String: String]) -> Data {
  var components = URLComponents()
  components.queryItems = pairs.map { key, value in URLQueryItem(name: key, value: value) }
  return (components.percentEncodedQuery ?? "").data(using: .utf8)!
}

private extension Environment {
  var tokenEndpoint: URL {
    URL(string: "\(self.apiAuthBaseUrl)/v1/token")!
  }
}

private final class ProtectedFlag: @unchecked Sendable {
  private let lock = NSLock()
  private var _value = false

  var value: Bool {
    get { lock.withLock { _value } }
    set { lock.withLock { _value = newValue } }
  }
}

private final class RecordCache: @unchecked Sendable {
  private enum State {
    case unknown
    case loaded(VitalJWTAuthRecord?)
  }

  private let lock = NSLock()
  private var state = State.unknown
  /// Incremented by every write, so a read that races with a write cannot cache the stale value.
  private var generation = 0

  func read(_ load: () throws -> VitalJWTAuthRecord?) throws -> VitalJWTAuthRecord? {
    let (cached, readGeneration): (VitalJWTAuthRecord??, Int) = lock.withLock {
      if case let .loaded(record) = state {
        return (.some(record), generation)
      }
      return (nil, generation)
    }

    if let cached {
      return cached
    }

    let record = try load()

    lock.withLock {
      if generation == readGeneration {
        state = .loaded(record)
      }
    }
    return record
  }

  func store(_ record: VitalJWTAuthRecord?) {
    lock.withLock {
      generation += 1
      state = .loaded(record)
    }
  }

  func invalidate() {
    lock.withLock {
      generation += 1
      state = .unknown
    }
  }
}
