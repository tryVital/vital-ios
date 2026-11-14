import XCTest
import Security
import Combine
import UIKit

@testable @_spi(VitalSDKInternals) import VitalCore

/// These tests use real session reconciliation and token exchange with an isolated keychain and transport.
final class VitalJWTSessionTests: XCTestCase {
  private let externalID = "session-test-external-user"
  private let sdkUserID = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
  private let teamID = "22222222-2222-4222-8222-222222222222"
  private let sdkEnvironment = Environment.sandbox(.us)
  private var previousSecureStorage: VitalSecureStorage!
  private var previousStartupStorage: SDKStartupParamsStorage!
  private var previousClient: VitalClient!
  private var session: URLSession!
  private var auth: VitalJWTAuth!
  private var client: VitalClient!
  private var state: SessionTestState!

  override func setUp() async throws {
    previousSecureStorage = Current.secureStorage
    previousStartupStorage = Current.startupParamsStorage
    previousClient = VitalClient.sharedNoAutoConfig
    state = SessionTestState()
    let state = self.state!
    Current.secureStorage = VitalSecureStorage(keychain: Keychain(
      set: { data, key in
        try state.lock.withLock {
          if state.locked || state.rejectWrites { throw VitalKeychainError.interactionNotAllowed }
          state.records[key] = data
        }
      },
      get: { key in
        try state.lock.withLock {
          if state.locked { throw VitalKeychainError.interactionNotAllowed }
          return state.records[key]
        }
      },
      clean: { key in
        try state.lock.withLock {
          state.deleteCount += 1
          if state.locked || state.rejectDeletes { throw VitalKeychainError.interactionNotAllowed }
          _ = state.records.removeValue(forKey: key)
        }
      }
    ))
    Current.startupParamsStorage = SDKStartupParamsStorage()
    Current.startupParamsStorage.get = { state.lock.withLock { state.params } }
    Current.startupParamsStorage.set = { value in state.lock.withLock { state.params = value } }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [SessionTestURLProtocol.self]
    session = URLSession(configuration: configuration)
    auth = VitalJWTAuth(session: session)
    client = VitalClient(storage: VitalCoreStorage(storage: .debug), jwtAuth: auth)
    VitalClient.setClient(client)
    client.setConfiguration(strategy: .jwt(sdkEnvironment), configuration: .init(), apiVersion: "v2")
    client.registerSignoutTask {
      state.lock.withLock { state.cleanupCount += 1 }
    } completion: {}
    state.params = SDKStartupParams(externalUserId: externalID, userId: sdkUserID, authStrategy: .jwt(sdkEnvironment))
    SessionTestURLProtocol.handler = { protocolInstance in protocolInstance.respond(status: 200, body: Self.exchangeResponse) }
  }

  override func tearDown() async throws {
    state.lock.withLock {
      state.locked = false
      state.rejectWrites = false
      state.rejectDeletes = false
    }
    // Finish lifecycle work while the isolated globals still belong to this test.
    await client.signOut()
    session.invalidateAndCancel()
    SessionTestURLProtocol.handler = nil
    VitalClient.setClient(previousClient)
    Current.secureStorage = previousSecureStorage
    Current.startupParamsStorage = previousStartupStorage
  }

  func testMissingRecordSameExternalUserSignsOutAndExchangesAgain() async throws {
    XCTAssertFalse(VitalClient.status.contains(.signedIn))
    XCTAssertNil(VitalClient.currentUserId)
    try await identify()
    XCTAssertEqual(state.cleanupCount, 1)
    XCTAssertEqual(state.authenticateCount, 1)
    XCTAssertTrue(VitalClient.status.contains(.signedIn))
    let token = try await auth.withAccessToken { $0 }
    XCTAssertEqual(token, "new-access")
    XCTAssertEqual(VitalClient.identifiedExternalUser, externalID)
  }

  func testCorruptRecordSameExternalUserSignsOutAndExchangesAgain() async throws {
    state.records["vital_jwt_auth"] = Data("invalid-json".utf8)
    XCTAssertFalse(VitalClient.status.contains(.signedIn))
    XCTAssertNil(VitalClient.currentUserId)
    try await identify()
    XCTAssertEqual(state.cleanupCount, 1)
    XCTAssertEqual(state.authenticateCount, 1)
    XCTAssertTrue(VitalClient.status.contains(.signedIn))
  }

  func testLockedKeychainReportsExplicitErrorWithoutCleanup() async throws {
    try seedRecord()
    let original = state.records
    state.locked = true
    XCTAssertFalse(VitalClient.status.contains(.signedIn))
    XCTAssertNil(VitalClient.currentUserId)
    do {
      try await identify()
      XCTFail("Expected inaccessible keychain error")
    } catch {
      XCTAssertEqual(error as? VitalJWTAuthError, .keychainInaccessible)
    }
    XCTAssertEqual(state.records, original)
    XCTAssertEqual(state.cleanupCount, 0)
    XCTAssertEqual(state.authenticateCount, 0)
    XCTAssertEqual(VitalClient.identifiedExternalUser, externalID)
  }

  func testExistingJWTStartupParamsConfigureWhileKeychainIsLocked() async throws {
    try seedRecord()
    client.configuration.clean()
    state.locked = true

    VitalClient.automaticConfiguration()

    XCTAssertEqual(client.configuration.value?.authStrategy, .jwt(sdkEnvironment))
    XCTAssertEqual(state.params?.userId, sdkUserID)
    XCTAssertTrue(VitalClient.status.contains(.configured))
    do {
      try await identify()
      XCTFail("Expected inaccessible keychain error")
    } catch {
      XCTAssertEqual(error as? VitalJWTAuthError, .keychainInaccessible)
    }
    XCTAssertEqual(state.cleanupCount, 0)
    XCTAssertEqual(state.deleteCount, 0)
    XCTAssertEqual(state.authenticateCount, 0)
  }

  func testExistingAPIKeyStartupParamsConfigureWhileKeychainIsLocked() {
    state.params = SDKStartupParams(externalUserId: externalID, userId: sdkUserID,
                                   authStrategy: .apiKey("test-key", sdkEnvironment))
    client.configuration.clean()
    state.locked = true

    VitalClient.automaticConfiguration()

    XCTAssertEqual(client.configuration.value?.authStrategy, .apiKey("test-key", sdkEnvironment))
    XCTAssertEqual(VitalClient.status, [.configured, .signedIn, .useApiKey])
    XCTAssertEqual(state.cleanupCount, 0)
  }

  func testLegacyJWTMigrationDefersUntilUnlockWithoutStartupParams() async throws {
    try seedRecord()
    let original = state.records
    state.params = nil
    client.configuration.clean()
    state.locked = true

    VitalClient.automaticConfiguration()
    XCTAssertNil(state.params)
    XCTAssertNil(client.configuration.value)
    XCTAssertEqual(state.records, original)
    XCTAssertEqual(state.cleanupCount, 0)
    XCTAssertEqual(state.deleteCount, 0)

    // Repeated attempts and an early notification must preserve the unlock retry.
    VitalClient.automaticConfiguration()
    NotificationCenter.default.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
    XCTAssertNil(state.params)
    XCTAssertNil(client.configuration.value)

    state.lock.withLock { state.locked = false }
    NotificationCenter.default.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
    // Inspect raw state before any API that could itself trigger automatic configuration.
    XCTAssertEqual(state.params?.userId, sdkUserID)
    XCTAssertEqual(state.params?.authStrategy, .jwt(sdkEnvironment))
    XCTAssertEqual(client.configuration.value?.authStrategy, .jwt(sdkEnvironment))
    try await identify()
    XCTAssertEqual(state.cleanupCount, 0)
    XCTAssertEqual(VitalClient.identifiedExternalUser, externalID)
    XCTAssertTrue(VitalClient.status.contains(.signedIn))
  }

  func testLegacyAPIKeyMigrationRetriesAfterUnlock() throws {
    let restoration = VitalClientRestorationState(configuration: .init(), apiVersion: "v2",
                                                  apiKey: "test-key", environment: sdkEnvironment, strategy: nil)
    try Current.secureStorage.set(value: restoration, key: legacyRestorationStateKey)
    try Current.secureStorage.set(value: sdkUserID.uuidString, key: legacyUserIdKey)
    state.params = nil
    client.configuration.clean()
    state.locked = true

    VitalClient.automaticConfiguration()
    XCTAssertNil(state.params)
    XCTAssertNil(client.configuration.value)

    state.lock.withLock { state.locked = false }
    NotificationCenter.default.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
    XCTAssertEqual(state.params?.userId, sdkUserID)
    XCTAssertEqual(client.configuration.value?.authStrategy, .apiKey("test-key", sdkEnvironment))
    XCTAssertEqual(state.cleanupCount, 0)
  }

  func testRestoredJWTWithMissingCredentialsSignsOutOnlyAfterUnlock() async throws {
    client.configuration.clean()
    state.locked = true
    let completed = expectation(description: "Restored broken session cleaned after unlock")
    let state = self.state!
    client.registerSignoutTask {} completion: {
      if state.lock.withLock({ state.cleanupCount == 1 }) { completed.fulfill() }
    }

    VitalClient.automaticConfiguration()
    XCTAssertEqual(state.params?.userId, sdkUserID)
    XCTAssertEqual(client.configuration.value?.authStrategy, .jwt(sdkEnvironment))
    do {
      try await identify()
      XCTFail("Expected inaccessible keychain error")
    } catch {
      XCTAssertEqual(error as? VitalJWTAuthError, .keychainInaccessible)
    }
    XCTAssertEqual(state.cleanupCount, 0)

    state.lock.withLock { state.locked = false }
    NotificationCenter.default.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
    await fulfillment(of: [completed], timeout: 5)
    XCTAssertEqual(state.cleanupCount, 1)
    XCTAssertNil(state.params)
    XCTAssertNil(client.configuration.value)
  }

  func testFailedKeychainWriteDoesNotReportSuccessfulIdentification() async throws {
    state.rejectWrites = true
    do {
      try await identify()
      XCTFail("Expected failed token persistence to surface")
    } catch {
      XCTAssertEqual(error as? VitalJWTAuthError, .keychainInaccessible)
    }
    XCTAssertEqual(state.authenticateCount, 1)
    XCTAssertNil(state.records["vital_jwt_auth"])
    XCTAssertNil(VitalClient.identifiedExternalUser)
    XCTAssertFalse(VitalClient.status.contains(.signedIn))
  }

  func testFailedCredentialDeletionPreservesSessionAndSkipsCleanup() async throws {
    try seedRecord()
    let original = state.records
    state.rejectDeletes = true
    await client.signOut()
    XCTAssertEqual(state.records, original)
    XCTAssertEqual(state.cleanupCount, 0)
    XCTAssertEqual(VitalClient.identifiedExternalUser, externalID)
    XCTAssertTrue(VitalClient.status.contains(.signedIn))
  }

  func testFailedRefreshPersistencePreservesSessionAndRetriesPreviousRefreshToken() async throws {
    try seedRecord()
    let state = self.state!
    let originalRecords = state.records
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    let originalParams = try encoder.encode(state.params)
    SessionTestURLProtocol.handler = { protocolInstance in
      var components = URLComponents()
      components.percentEncodedQuery = String(data: protocolInstance.requestBody(), encoding: .utf8)
      let refreshToken = components.queryItems?.first { $0.name == "refresh_token" }?.value
      state.lock.withLock { state.refreshTokens.append(refreshToken) }
      protocolInstance.respond(status: 200, body: Self.exchangeResponse)
    }
    state.lock.withLock { state.rejectWrites = true }

    do {
      try await auth.refreshToken()
      XCTFail("Expected failed refresh persistence to surface")
    } catch {
      XCTAssertEqual(error as? VitalJWTAuthError, .keychainInaccessible)
    }

    XCTAssertEqual(state.lock.withLock { state.refreshTokens }, ["old-refresh"])
    XCTAssertEqual(state.records, originalRecords)
    XCTAssertEqual(try encoder.encode(state.params), originalParams)
    XCTAssertEqual(state.cleanupCount, 0)
    XCTAssertEqual(state.deleteCount, 0)
    XCTAssertEqual(state.authenticateCount, 0)
    XCTAssertTrue(VitalClient.status.contains(.signedIn))
    let previousAccessToken = try await auth.withAccessToken { $0 }
    XCTAssertEqual(previousAccessToken, "old-access")

    state.lock.withLock { state.rejectWrites = false }
    try await auth.refreshToken()

    XCTAssertEqual(state.lock.withLock { state.refreshTokens }, ["old-refresh", "old-refresh"])
    let stored = try XCTUnwrap(state.records["vital_jwt_auth"])
    let replacement = try JSONDecoder().decode(SessionTestRecord.self, from: stored)
    XCTAssertEqual(replacement.accessToken, "new-access")
    XCTAssertEqual(replacement.refreshToken, "new-refresh")
    XCTAssertEqual(replacement.userId, sdkUserID.uuidString)
    XCTAssertGreaterThan(replacement.expiry, Date())
    XCTAssertEqual(try encoder.encode(state.params), originalParams)
    XCTAssertEqual(state.cleanupCount, 0)
    XCTAssertEqual(state.deleteCount, 0)
    XCTAssertEqual(state.authenticateCount, 0)
    let newAccessToken = try await auth.withAccessToken { $0 }
    XCTAssertEqual(newAccessToken, "new-access")
  }

  func testCorruptCredentialDeletionFailureDoesNotAuthenticateOrCleanup() async throws {
    let corruptRecord = Data("invalid-json".utf8)
    state.records["vital_jwt_auth"] = corruptRecord
    state.rejectDeletes = true
    do {
      try await identify()
      XCTFail("Expected failed credential deletion to surface")
    } catch {
      XCTAssertEqual(error as? VitalJWTAuthError, .keychainInaccessible)
    }
    XCTAssertEqual(state.records["vital_jwt_auth"], corruptRecord)
    XCTAssertEqual(state.cleanupCount, 0)
    XCTAssertEqual(state.authenticateCount, 0)
    XCTAssertEqual(VitalClient.identifiedExternalUser, externalID)
  }

  func testPendingReauthenticationExchangesWithoutCleanup() async throws {
    try seedRecord(pending: true)
    XCTAssertTrue(VitalClient.status.contains(.pendingReauthentication))
    try await identify()
    XCTAssertEqual(state.cleanupCount, 0)
    XCTAssertEqual(state.authenticateCount, 1)
    XCTAssertTrue(VitalClient.status.contains(.signedIn))
    XCTAssertFalse(VitalClient.status.contains(.pendingReauthentication))
  }

  func testValidRecordSameExternalUserIsPreserved() async throws {
    try seedRecord()
    let original = state.records["vital_jwt_auth"]
    XCTAssertTrue(VitalClient.status.contains(.signedIn))
    try await identify()
    XCTAssertEqual(state.authenticateCount, 0)
    XCTAssertEqual(state.cleanupCount, 0)
    XCTAssertEqual(state.records["vital_jwt_auth"], original)
  }

  func testAPIKeySameExternalUserDoesNotReadKeychainOrAuthenticate() async throws {
    state.params = SDKStartupParams(externalUserId: externalID, userId: sdkUserID, authStrategy: .apiKey("test-key", sdkEnvironment))
    state.locked = true
    XCTAssertTrue(VitalClient.status.contains(.signedIn))
    try await identify()
    XCTAssertEqual(state.authenticateCount, 0)
    XCTAssertEqual(state.cleanupCount, 0)
  }

  func testPendingJWTToDifferentAPIKeyUserCleansAndReconfigures() async throws {
    try seedRecord(pending: true)
    let replacementUser = UUID()
    try await VitalClient.identifyExternalUser("replacement-external-user") { _ in
      .apiKey(key: "replacement-key", userId: replacementUser.uuidString, self.sdkEnvironment)
    }
    XCTAssertEqual(state.cleanupCount, 1)
    XCTAssertNil(state.records["vital_jwt_auth"])
    XCTAssertEqual(state.params?.userId, replacementUser)
    XCTAssertEqual(client.configuration.value?.authStrategy, .apiKey("replacement-key", sdkEnvironment))
    XCTAssertEqual(VitalClient.status, [.configured, .signedIn, .useApiKey])
  }

  func testMissingRecordDeletionFailureDoesNotEnqueueAnotherInvalidation() async throws {
    state.rejectDeletes = true
    let invalidations = SessionTestEventCount()
    let observation = auth.statusDidChange.sink { reason in
      if reason == .userNoLongerValid {
        invalidations.lock.withLock { invalidations.value += 1 }
      }
    }
    defer { observation.cancel() }
    do {
      try await identify()
      XCTFail("Expected deletion failure")
    } catch {
      XCTAssertEqual(error as? VitalJWTAuthError, .keychainInaccessible)
    }
    // PassthroughSubject delivers synchronously: no event means no automatic retry was queued.
    XCTAssertEqual(invalidations.lock.withLock { invalidations.value }, 0)
    XCTAssertEqual(state.deleteCount, 1)
    XCTAssertEqual(state.cleanupCount, 0)
    XCTAssertEqual(state.authenticateCount, 0)
    XCTAssertEqual(VitalClient.identifiedExternalUser, externalID)
  }

  func testAutomaticConfigurationCleansBrokenRestoredJWTSession() async throws {
    let completed = expectation(description: "Restored broken session cleaned")
    let state = self.state!
    client = VitalClient(storage: VitalCoreStorage(storage: .debug), jwtAuth: auth)
    client.registerSignoutTask {
      state.lock.withLock { state.cleanupCount += 1 }
    } completion: {
      if state.lock.withLock({ state.cleanupCount == 1 }) { completed.fulfill() }
    }
    VitalClient.setClient(client)
    VitalClient.automaticConfiguration()
    await fulfillment(of: [completed], timeout: 5)
    XCTAssertEqual(state.cleanupCount, 1)
    XCTAssertNil(state.params)
    XCTAssertNil(client.configuration.value)
    XCTAssertFalse(VitalClient.status.contains(.signedIn))
  }

  func testKeychainAddsThenUpdatesExistingItem() throws {
    let keychain = KeychainSwift(keyPrefix: "vital-session-test-\(UUID().uuidString)-")
    defer { keychain.delete("record") }
    let first = Data("first-value".utf8)
    let replacement = Data("replacement-value".utf8)
    let added = keychain.set(first, forKey: "record", withAccess: .accessibleAfterFirstUnlock)
    if !added, keychain.lastResultCode == errSecMissingEntitlement {
      throw XCTSkip("Live Keychain testing requires a host app with Keychain entitlements.")
    }
    XCTAssertTrue(added, "Keychain add failed: \(keychain.lastResultCode)")
    XCTAssertEqual(try keychain.getData("record"), first)
    XCTAssertTrue(keychain.set(replacement, forKey: "record", withAccess: .accessibleAfterFirstUnlock),
                  "Keychain update failed: \(keychain.lastResultCode)")
    XCTAssertEqual(try keychain.getData("record"), replacement)
  }

  func testLateRefreshSuccessCannotOverwriteNewSignIn() async throws {
    try await verifyLateRefresh(status: 200, body: Data("{\"expires_in\":3600,\"refresh_token\":\"stale-refresh\",\"access_token\":\"stale-access\"}".utf8))
  }

  func testLateInvalidTokenCannotDeleteNewSignIn() async throws {
    try await verifyLateRefresh(status: 401, body: Data("{\"detail\":{\"error_type\":\"invalid_token\"}}".utf8))
  }

  private func verifyLateRefresh(status: Int, body: Data) async throws {
    try seedRecord()
    let started = expectation(description: "Refresh request suspended")
    let pending = SessionTestPendingRequest()
    SessionTestURLProtocol.handler = { protocolInstance in
      let isRefresh = pending.lock.withLock { () -> Bool in
        guard pending.request == nil else { return false }
        pending.request = protocolInstance
        return true
      }
      if isRefresh {
        started.fulfill()
      } else {
        protocolInstance.respond(status: 200, body: Self.exchangeResponse)
      }
    }
    let oldRefresh = Task { try await auth.refreshToken() }
    await fulfillment(of: [started], timeout: 5)
    await client.signOut()
    try await identify()
    pending.lock.withLock { pending.request }?.respond(status: status, body: body)
    do {
      try await oldRefresh.value
      XCTFail("Old refresh should be cancelled by session revision change")
    } catch {
      XCTAssertTrue(error is CancellationError)
    }
    let token = try await auth.withAccessToken { $0 }
    XCTAssertEqual(token, "new-access")
    XCTAssertTrue(VitalClient.status.contains(.signedIn))
    XCTAssertEqual(state.cleanupCount, 1)
  }

  private func identify() async throws {
    let token = try rawSignInToken()
    let state = self.state!
    try await VitalClient.identifyExternalUser(externalID) { _ in
      state.lock.withLock { state.authenticateCount += 1 }
      return .signInToken(rawToken: token)
    }
  }

  private func seedRecord(pending: Bool = false) throws {
    let record = SessionTestRecord(environment: sdkEnvironment, userId: sdkUserID.uuidString, teamId: teamID,
                                   gcipTenantId: "test-tenant", publicApiKey: "test-public-key",
                                   accessToken: "old-access", refreshToken: "old-refresh",
                                   expiry: Date().addingTimeInterval(3600), pendingReauthentication: pending)
    try Current.secureStorage.set(value: record, key: "vital_jwt_auth")
  }

  private func rawSignInToken() throws -> String {
    let header = Data("{\"alg\":\"RS256\",\"typ\":\"JWT\"}".utf8).base64EncodedString()
    let claims = try JSONSerialization.data(withJSONObject: [
      "iss": "id-signer-sandbox-us@vital-id-sandbox-us.iam.gserviceaccount.com",
      "uid": sdkUserID.uuidString, "tenant_id": "test-tenant", "claims": ["vital_team_id": teamID]
    ]).base64EncodedString()
    return try JSONSerialization.data(withJSONObject: [
      "public_key": "test-public-key", "user_token": "\(header).\(claims).test-signature"
    ]).base64EncodedString()
  }

  private static let exchangeResponse = Data("{\"expires_in\":3600,\"refresh_token\":\"new-refresh\",\"access_token\":\"new-access\"}".utf8)
}

private final class SessionTestState: @unchecked Sendable {
  let lock = NSLock()
  var records: [String: Data] = [:]
  var params: SDKStartupParams?
  var locked = false
  var rejectWrites = false
  var rejectDeletes = false
  var cleanupCount = 0
  var deleteCount = 0
  var authenticateCount = 0
  var refreshTokens: [String?] = []
}

private final class SessionTestEventCount: @unchecked Sendable {
  let lock = NSLock()
  var value = 0
}

private struct SessionTestRecord: Codable {
  let environment: Environment
  let userId: String
  let teamId: String
  let gcipTenantId: String
  let publicApiKey: String
  let accessToken: String
  let refreshToken: String
  let expiry: Date
  let pendingReauthentication: Bool
}

private final class SessionTestPendingRequest: @unchecked Sendable {
  let lock = NSLock()
  var request: SessionTestURLProtocol?
}

private final class SessionTestURLProtocol: URLProtocol {
  static var handler: ((SessionTestURLProtocol) -> Void)?
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    guard let handler = Self.handler else { return }
    handler(self)
  }
  override func stopLoading() {}
  func requestBody() -> Data {
    if let body = request.httpBody { return body }
    guard let stream = request.httpBodyStream else { return Data() }
    stream.open()
    defer { stream.close() }
    var body = Data()
    var buffer = [UInt8](repeating: 0, count: 1024)
    while true {
      let count = stream.read(&buffer, maxLength: buffer.count)
      guard count > 0 else { return body }
      body.append(contentsOf: buffer.prefix(count))
    }
  }
  func respond(status: Int, body: Data) {
    let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: body)
    client?.urlProtocolDidFinishLoading(self)
  }
}
