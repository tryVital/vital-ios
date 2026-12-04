import XCTest

@_spi(VitalSDKInternals) @testable import VitalCore
@testable import VitalHealthKit

final class SyncProgressStoreTests: XCTestCase {
  func testKeychainInaccessibleIsExpectedError() throws {
    try assertRecordedError(VitalJWTAuthError.keychainInaccessible, status: .expectedError)
  }

  func testRawKeychainInteractionNotAllowedIsExpectedError() throws {
    try assertRecordedError(VitalKeychainError.interactionNotAllowed, status: .expectedError)
  }

  func testSignOutInProgressIsExpectedError() throws {
    try assertRecordedError(VitalClient.Error.notConfigured, status: .expectedError)
  }

  func testNotSignedInRemainsError() throws {
    try assertRecordedError(VitalJWTAuthError.notSignedIn, status: .error)
  }

  func testNeedsReauthenticationRemainsError() throws {
    try assertRecordedError(VitalJWTAuthError.needsReauthentication, status: .error)
  }

  func testInvalidUserRemainsError() throws {
    try assertRecordedError(VitalJWTAuthError.invalidUser, status: .error)
  }

  func testUnrelatedErrorRemainsError() throws {
    try assertRecordedError(URLError(.notConnectedToInternet), status: .error)
  }

  private func assertRecordedError(
    _ error: any Error,
    status: SyncProgress.SyncStatus,
    file: StaticString = #filePath,
    line: UInt = #line
  ) throws {
    let store = SyncProgressStore()
    let syncID = SyncProgress.SyncID(resource: .body, tags: [])
    let context = "Uploading body"
    store.recordSync(syncID, .started)

    store.recordError(syncID, error, context: context)

    let sync = try XCTUnwrap(
      store.get().backfillTypes[syncID.resource.backfillType]?.latestSync,
      file: file,
      line: line
    )
    XCTAssertEqual(sync.start, syncID.start, file: file, line: line)
    XCTAssertEqual(sync.statuses.map(\.type), [.started, status], file: file, line: line)
    XCTAssertEqual(
      sync.statuses.last?.errorDetails,
      "\(context) \(summarizeError(error))",
      file: file,
      line: line
    )
  }
}
