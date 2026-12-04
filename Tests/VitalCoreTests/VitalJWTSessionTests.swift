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
  private var previousLegacyJWTGistStorage: LegacyJWTGistStorage!
  private var previousSignOutEpochStorage: SignOutEpochStorage!
  private var previousIsProtectedDataAvailable: (() -> Bool)!
  private var previousClient: VitalClient!
  private var session: URLSession!
  private var auth: VitalJWTAuth!
  private var client: VitalClient!
  private var state: SessionTestState!

  override func setUp() async throws {
    previousSecureStorage = Current.secureStorage
    previousStartupStorage = Current.startupParamsStorage
    previousLegacyJWTGistStorage = Current.legacyJWTGistStorage
    previousSignOutEpochStorage = Current.signOutEpochStorage
    previousIsProtectedDataAvailable = Current.isProtectedDataAvailable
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
    Current.legacyJWTGistStorage = LegacyJWTGistStorage()
    Current.legacyJWTGistStorage.get = { state.lock.withLock { state.legacyGist } }
    Current.legacyJWTGistStorage.set = { value in state.lock.withLock { state.legacyGist = value } }
    Current.signOutEpochStorage = SignOutEpochStorage()
    Current.signOutEpochStorage.get = { state.lock.withLock { state.signOutEpoch } }
    Current.signOutEpochStorage.set = { value in state.lock.withLock { state.signOutEpoch = value } }
    // A locked Keychain simulates the device before first unlock.
    Current.isProtectedDataAvailable = { state.lock.withLock { !state.locked } }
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
    Current.legacyJWTGistStorage = previousLegacyJWTGistStorage
    Current.signOutEpochStorage = previousSignOutEpochStorage
    Current.isProtectedDataAvailable = previousIsProtectedDataAvailable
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

  func testLockedKeychainSameExternalUserIsNoOp() async throws {
    try seedRecord()
    let original = state.records
    state.locked = true
    XCTAssertTrue(VitalClient.status.contains(.signedIn))
    XCTAssertEqual(VitalClient.currentUserId, sdkUserID.uuidString)

    try await identify()

    XCTAssertEqual(state.records, original)
    XCTAssertEqual(state.cleanupCount, 0)
    XCTAssertEqual(state.authenticateCount, 0)
    XCTAssertEqual(VitalClient.identifiedExternalUser, externalID)
    XCTAssertTrue(VitalClient.status.contains(.signedIn))
  }

  func testLockedKeychainDifferentExternalUserReportsExplicitErrorWithoutCleanup() async throws {
    try seedRecord()
    let original = state.records
    state.locked = true

    do {
      try await identify(externalUserId: "another-external-user")
      XCTFail("Expected inaccessible keychain error")
    } catch {
      XCTAssertEqual(error as? VitalJWTAuthError, .keychainInaccessible)
    }

    XCTAssertEqual(state.records, original)
    XCTAssertEqual(state.cleanupCount, 0)
    XCTAssertEqual(state.authenticateCount, 0)
    XCTAssertEqual(VitalClient.identifiedExternalUser, externalID)
  }

  func testSignOutFromAuthenticateCallbackDoesNotDeadlock() async throws {
    try seedRecord()
    let token = try rawSignInToken()
    let state = self.state!
    let client = self.client!

    try await VitalClient.identifyExternalUser("another-external-user") { _ in
      state.lock.withLock { state.authenticateCount += 1 }
      await client.signOut()
      return .signInToken(rawToken: token)
    }

    XCTAssertEqual(state.authenticateCount, 1)
    XCTAssertEqual(state.cleanupCount, 1)
    XCTAssertEqual(VitalClient.identifiedExternalUser, "another-external-user")
    XCTAssertTrue(VitalClient.status.contains(.signedIn))
  }

  func testExistingJWTStartupParamsConfigureWhileKeychainIsLocked() async throws {
    try seedRecord()
    client.configuration.clean()
    state.locked = true

    VitalClient.automaticConfiguration()

    XCTAssertEqual(client.configuration.value?.authStrategy, .jwt(sdkEnvironment))
    XCTAssertEqual(state.params?.userId, sdkUserID)
    XCTAssertTrue(VitalClient.status.contains(.configured))
    // Same external user: a no-op until the session can be verified.
    try await identify()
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
    seedLegacyGist()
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
    XCTAssertNil(state.legacyGist)
    try await identify()
    XCTAssertEqual(state.cleanupCount, 0)
    XCTAssertEqual(VitalClient.identifiedExternalUser, externalID)
    XCTAssertTrue(VitalClient.status.contains(.signedIn))
  }

  func testReinstallDoesNotRestoreJWTRecordWithoutLegacyGist() throws {
    try seedRecord()
    state.params = nil
    client.configuration.clean()

    VitalClient.automaticConfiguration()
    XCTAssertNil(state.params)
    XCTAssertNil(client.configuration.value)
    XCTAssertNil(state.records["vital_jwt_auth"])
    XCTAssertEqual(state.cleanupCount, 0)
    XCTAssertFalse(VitalClient.status.contains(.signedIn))
  }

  func testReinstallDoesNotRestoreJWTRecordWithMismatchedLegacyGist() throws {
    try seedRecord()
    state.legacyGist = LegacyJWTAuthRecordGist(environment: sdkEnvironment, userId: UUID().uuidString, teamId: teamID)
    state.params = nil
    client.configuration.clean()

    VitalClient.automaticConfiguration()
    XCTAssertNil(state.params)
    XCTAssertNil(client.configuration.value)
    XCTAssertNil(state.records["vital_jwt_auth"])
    XCTAssertNil(state.legacyGist)
  }

  func testReinstallDetectionDefersUntilUnlock() throws {
    try seedRecord()
    let original = state.records
    state.params = nil
    client.configuration.clean()
    state.locked = true

    VitalClient.automaticConfiguration()
    XCTAssertEqual(state.records, original)
    XCTAssertEqual(state.deleteCount, 0)

    state.lock.withLock { state.locked = false }
    NotificationCenter.default.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
    XCTAssertNil(state.params)
    XCTAssertNil(client.configuration.value)
    XCTAssertNil(state.records["vital_jwt_auth"])
  }

  func testOrphanedJWTRecordDoesNotBlockLegacyAPIKeyMigration() throws {
    try seedRecord()
    let restoration = VitalClientRestorationState(configuration: .init(), apiVersion: "v2",
                                                  apiKey: "test-key", environment: sdkEnvironment, strategy: nil)
    try Current.secureStorage.set(value: restoration, key: legacyRestorationStateKey)
    try Current.secureStorage.set(value: sdkUserID.uuidString, key: legacyUserIdKey)
    state.params = nil
    client.configuration.clean()

    VitalClient.automaticConfiguration()
    XCTAssertNil(state.records["vital_jwt_auth"])
    XCTAssertEqual(state.params?.userId, sdkUserID)
    XCTAssertEqual(client.configuration.value?.authStrategy, .apiKey("test-key", sdkEnvironment))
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
    // Same external user: a no-op until the session can be verified.
    try await identify()
    XCTAssertEqual(state.cleanupCount, 0)
    XCTAssertEqual(state.authenticateCount, 0)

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

  func testExplicitSignOutCompletesWhenCredentialDeletionFails() async throws {
    try seedRecord()
    state.rejectDeletes = true
    await client.signOut()
    XCTAssertNotNil(state.records["vital_jwt_auth"])
    XCTAssertEqual(state.cleanupCount, 1)
    XCTAssertNil(state.params)
    XCTAssertNil(client.configuration.value)

    // The undeleted record is an orphan: it must not sign the user back in, and is discarded.
    state.lock.withLock { state.rejectDeletes = false }
    VitalClient.automaticConfiguration()
    XCTAssertNil(state.records["vital_jwt_auth"])
    XCTAssertNil(state.params)
    XCTAssertNil(VitalClient.identifiedExternalUser)
    XCTAssertFalse(VitalClient.status.contains(.signedIn))
  }

  func testStaleLegacyGistCannotReviveUndeletedRecordAfterSignOut() async throws {
    // Upgraded from an SDK version that wrote both startup params and the legacy gist.
    try seedRecord()
    seedLegacyGist()
    state.rejectDeletes = true
    await client.signOut()
    XCTAssertNil(state.params)
    XCTAssertNil(state.legacyGist)

    state.lock.withLock { state.rejectDeletes = false }
    VitalClient.automaticConfiguration()
    XCTAssertNil(state.records["vital_jwt_auth"])
    XCTAssertNil(state.params)
    XCTAssertFalse(VitalClient.status.contains(.signedIn))
  }

  func testSameUserSignInAfterFailedDeletionExchangesAgain() async throws {
    try seedRecord()
    state.rejectDeletes = true
    await client.signOut()
    XCTAssertNotNil(state.records["vital_jwt_auth"])

    // The orphan is still undeletable when the same user identifies again.
    try await identify()
    XCTAssertEqual(state.authenticateCount, 1)
    let stored = try XCTUnwrap(state.records["vital_jwt_auth"])
    let record = try JSONDecoder().decode(SessionTestRecord.self, from: stored)
    XCTAssertEqual(record.refreshToken, "new-refresh")
    XCTAssertEqual(VitalClient.identifiedExternalUser, externalID)
    XCTAssertTrue(VitalClient.status.contains(.signedIn))

    // The new record is owned by this process: migration must not discard it.
    state.lock.withLock { state.rejectDeletes = false }
    state.params = nil
    client.configuration.clean()
    VitalClient.automaticConfiguration()
    XCTAssertNotNil(state.records["vital_jwt_auth"])
    XCTAssertEqual(state.params?.userId, sdkUserID)
  }

  func testDeprecatedSignInWhileConfiguredSurvivesRelaunch() async throws {
    // The SDK is already configured, so `shared` does not run migration during sign-in.
    state.params = nil
    XCTAssertNotNil(client.configuration.value)
    try await VitalClient.signIn(withRawToken: try rawSignInToken())
    XCTAssertEqual(state.params?.userId, sdkUserID)
    XCTAssertEqual(state.params?.authStrategy, .jwt(sdkEnvironment))

    // Relaunch: a new process has not authored the record.
    auth = VitalJWTAuth(session: session)
    client = VitalClient(storage: VitalCoreStorage(storage: .debug), jwtAuth: auth)
    VitalClient.setClient(client)
    VitalClient.automaticConfiguration()
    XCTAssertNotNil(state.records["vital_jwt_auth"])
    XCTAssertEqual(client.configuration.value?.authStrategy, .jwt(sdkEnvironment))
    XCTAssertTrue(VitalClient.status.contains(.signedIn))
  }

  func testAbandonedRecordIsUnusableDuringFailedSignOut() async throws {
    try seedRecord()
    state.rejectDeletes = true
    let client = self.client!
    let auth = self.auth!
    let outcomes = SessionTestEventCount()
    client.registerSignoutTask {
      // The record could not be deleted, but this process must no longer use it.
      do {
        _ = try await client.getUserId()
      } catch VitalClient.Error.notConfigured {
        outcomes.lock.withLock { outcomes.value += 1 }
      } catch {}
      do {
        _ = try await auth.withAccessToken { $0 }
      } catch VitalClient.Error.notConfigured {
        outcomes.lock.withLock { outcomes.value += 1 }
      } catch {}
    } completion: {}

    await client.signOut()
    XCTAssertNotNil(state.records["vital_jwt_auth"])
    XCTAssertEqual(outcomes.lock.withLock { outcomes.value }, 2)
  }

  func testSignOutRecordsNewEpochBeforeSignOutTasks() async throws {
    try seedRecord()
    let previousEpoch = UUID()
    state.signOutEpoch = previousEpoch
    let state = self.state!
    let epochsSeenByTasks = SessionTestEpochs()
    client.registerSignoutTask {
      epochsSeenByTasks.append(VitalClient.signOutEpoch)
    } completion: {}

    await client.signOut()

    let newEpoch = try XCTUnwrap(state.lock.withLock { state.signOutEpoch })
    XCTAssertNotEqual(newEpoch, previousEpoch)
    XCTAssertEqual(epochsSeenByTasks.values, [newEpoch])
  }

  func testLockedKeychainKeepsAPIKeySessionWhenIdentifyingWithJWT() async throws {
    let apiKeyParams = SDKStartupParams(userId: UUID(), authStrategy: .apiKey("test-key", sdkEnvironment))
    state.params = apiKeyParams
    client.setConfiguration(strategy: .apiKey("test-key", sdkEnvironment), configuration: .init(), apiVersion: "v2")
    state.locked = true

    do {
      try await identify()
      XCTFail("Expected inaccessible keychain error")
    } catch {
      XCTAssertEqual(error as? VitalJWTAuthError, .keychainInaccessible)
    }

    XCTAssertEqual(state.cleanupCount, 0)
    // Failed before asking the app for a sign-in token.
    XCTAssertEqual(state.authenticateCount, 0)
    XCTAssertEqual(state.params?.userId, apiKeyParams.userId)
    XCTAssertEqual(state.params?.authStrategy, .apiKey("test-key", sdkEnvironment))
    XCTAssertEqual(client.configuration.value?.authStrategy, .apiKey("test-key", sdkEnvironment))
  }

  func testDeprecatedSignInWithoutSessionBeforeFirstUnlockFailsBeforeExchange() async throws {
    state.params = nil
    state.locked = true
    let exchanges = SessionTestEventCount()
    SessionTestURLProtocol.handler = { protocolInstance in
      exchanges.lock.withLock { exchanges.value += 1 }
      protocolInstance.respond(status: 200, body: Self.exchangeResponse)
    }

    do {
      try await VitalClient.signIn(withRawToken: try rawSignInToken())
      XCTFail("Expected inaccessible keychain error")
    } catch {
      XCTAssertEqual(error as? VitalJWTAuthError, .keychainInaccessible)
    }

    XCTAssertEqual(exchanges.lock.withLock { exchanges.value }, 0)
    XCTAssertNil(state.params)
  }

  func testUnawaitedSignOutStartedInAuthenticateCallbackCompletesBeforeSignIn() async throws {
    try seedRecord()
    let token = try rawSignInToken()
    let state = self.state!
    let client = self.client!
    let spawned = SpawnedTask()

    try await VitalClient.identifyExternalUser("another-external-user") { _ in
      state.lock.withLock { state.authenticateCount += 1 }
      spawned.set(Task { await client.signOut() })
      // The spawned sign-out starts while the callback is still running.
      try await Task.sleep(nanoseconds: 200 * NSEC_PER_MSEC)
      return .signInToken(rawToken: token)
    }
    await spawned.value()

    // Identification waited for the sign-out, then signed in.
    XCTAssertEqual(state.cleanupCount, 1)
    XCTAssertEqual(VitalClient.identifiedExternalUser, "another-external-user")
    XCTAssertTrue(VitalClient.status.contains(.signedIn))
  }

  func testSignOutStartedAfterAuthenticateCallbackWaitsForIdentification() async throws {
    let token = try rawSignInToken()
    let state = self.state!
    let client = self.client!
    let spawned = SpawnedTask()
    state.params = nil

    try await VitalClient.identifyExternalUser(externalID) { _ in
      state.lock.withLock { state.authenticateCount += 1 }
      spawned.set(Task {
        // Starts after the callback has returned.
        try? await Task.sleep(nanoseconds: 200 * NSEC_PER_MSEC)
        await client.signOut()
      })
      return .signInToken(rawToken: token)
    }
    await spawned.value()

    // The sign-out ran after identification completed, and fully signed out.
    XCTAssertEqual(state.cleanupCount, 1)
    XCTAssertNil(state.params)
    XCTAssertNil(state.records["vital_jwt_auth"])
    XCTAssertFalse(VitalClient.status.contains(.signedIn))
  }

  func testIdentifyWithoutSessionBeforeFirstUnlockFailsBeforeAuthenticating() async throws {
    state.params = nil
    state.locked = true

    do {
      try await identify()
      XCTFail("Expected inaccessible keychain error")
    } catch {
      XCTAssertEqual(error as? VitalJWTAuthError, .keychainInaccessible)
    }

    XCTAssertEqual(state.authenticateCount, 0)
    XCTAssertEqual(state.cleanupCount, 0)
    XCTAssertNil(state.params)
  }

  func testAPIKeySameExternalUserBeforeFirstUnlockIsNoOp() async throws {
    let apiKeyParams = SDKStartupParams(
      externalUserId: externalID,
      userId: UUID(),
      authStrategy: .apiKey("test-key", sdkEnvironment)
    )
    state.params = apiKeyParams
    state.locked = true

    try await identify()

    XCTAssertEqual(state.authenticateCount, 0)
    XCTAssertEqual(state.cleanupCount, 0)
    XCTAssertEqual(state.params?.userId, apiKeyParams.userId)
  }

  func testLockedKeychainKeepsAPIKeySessionOnDeprecatedSignIn() async throws {
    let apiKeyParams = SDKStartupParams(userId: UUID(), authStrategy: .apiKey("test-key", sdkEnvironment))
    state.params = apiKeyParams
    client.setConfiguration(strategy: .apiKey("test-key", sdkEnvironment), configuration: .init(), apiVersion: "v2")
    state.locked = true

    do {
      try await VitalClient.signIn(withRawToken: try rawSignInToken())
      XCTFail("Expected inaccessible keychain error")
    } catch {
      XCTAssertEqual(error as? VitalJWTAuthError, .keychainInaccessible)
    }

    XCTAssertEqual(state.cleanupCount, 0)
    XCTAssertEqual(state.params?.userId, apiKeyParams.userId)
    XCTAssertEqual(client.configuration.value?.authStrategy, .apiKey("test-key", sdkEnvironment))
  }

  func testDeprecatedSignInOverAPIKeySessionSignsOutFirst() async throws {
    state.params = SDKStartupParams(userId: UUID(), authStrategy: .apiKey("test-key", sdkEnvironment))
    client.setConfiguration(strategy: .apiKey("test-key", sdkEnvironment), configuration: .init(), apiVersion: "v2")

    try await VitalClient.signIn(withRawToken: try rawSignInToken())

    // The API-key user's state is cleaned up before switching to the JWT user.
    XCTAssertEqual(state.cleanupCount, 1)
    XCTAssertEqual(state.params?.userId, sdkUserID)
    XCTAssertEqual(state.params?.authStrategy, .jwt(sdkEnvironment))
    XCTAssertTrue(VitalClient.status.contains(.signedIn))
  }

  func testInFlightWorkDuringSignOutFailsExpectedlyWithoutInvalidation() async throws {
    try seedRecord()
    let invalidations = SessionTestEventCount()
    let observation = auth.statusDidChange.sink { reason in
      if reason == .userNoLongerValid {
        invalidations.lock.withLock { invalidations.value += 1 }
      }
    }
    defer { observation.cancel() }
    let client = self.client!
    let readings = SessionTestEventCount()
    client.registerSignoutTask {
      // Credentials are gone, but startup params remain until pre-sign-out tasks finish.
      do {
        _ = try await client.getUserId()
        XCTFail("Expected in-flight work to fail")
      } catch {
        XCTAssertEqual(error as? VitalClient.Error, .notConfigured)
      }
      do {
        _ = try await self.auth.withAccessToken { $0 }
        XCTFail("Expected in-flight work to fail")
      } catch {
        XCTAssertEqual(error as? VitalClient.Error, .notConfigured)
      }
      readings.lock.withLock { readings.value += 1 }
    } completion: {}

    await client.signOut()
    XCTAssertEqual(readings.lock.withLock { readings.value }, 1)
    XCTAssertEqual(invalidations.lock.withLock { invalidations.value }, 0)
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

  func testPendingReauthenticationIsStillSignedIn() throws {
    try seedRecord(pending: true)
    XCTAssertTrue(VitalClient.status.contains(.signedIn))
    XCTAssertTrue(VitalClient.status.contains(.pendingReauthentication))
    XCTAssertEqual(VitalClient.currentUserId, sdkUserID.uuidString)
  }

  func testLockedKeychainIsStillSignedIn() throws {
    try seedRecord()
    state.lock.withLock { state.locked = true }
    XCTAssertTrue(VitalClient.status.contains(.signedIn))
    XCTAssertEqual(VitalClient.currentUserId, sdkUserID.uuidString)
  }

  func testRecordIsServedFromMemoryAfterFirstRead() async throws {
    try seedRecord()
    let unlockedToken = try await auth.withAccessToken { $0 }
    XCTAssertEqual(unlockedToken, "old-access")

    // Once read, the record no longer depends on Keychain availability.
    state.lock.withLock { state.locked = true }
    let lockedToken = try await auth.withAccessToken { $0 }
    XCTAssertEqual(lockedToken, "old-access")
    XCTAssertTrue(VitalClient.status.contains(.signedIn))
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

  private func identify(externalUserId: String? = nil) async throws {
    let token = try rawSignInToken()
    let state = self.state!
    try await VitalClient.identifyExternalUser(externalUserId ?? externalID) { _ in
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

  private func seedLegacyGist() {
    state.legacyGist = LegacyJWTAuthRecordGist(environment: sdkEnvironment, userId: sdkUserID.uuidString, teamId: teamID)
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
  var legacyGist: LegacyJWTAuthRecordGist?
  var signOutEpoch: UUID?
  var locked = false
  var rejectWrites = false
  var rejectDeletes = false
  var cleanupCount = 0
  var deleteCount = 0
  var authenticateCount = 0
  var refreshTokens: [String?] = []
}

private final class SessionTestEpochs: @unchecked Sendable {
  private let lock = NSLock()
  private var _values: [UUID?] = []

  var values: [UUID?] {
    lock.withLock { _values }
  }

  func append(_ epoch: UUID?) {
    lock.withLock { _values.append(epoch) }
  }
}

private final class SpawnedTask: @unchecked Sendable {
  private let lock = NSLock()
  private var task: Task<Void, Never>?

  func set(_ task: Task<Void, Never>) {
    lock.withLock { self.task = task }
  }

  func value() async {
    let task = lock.withLock { self.task }
    await task?.value
  }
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
