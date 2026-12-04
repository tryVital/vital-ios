import XCTest
import HealthKit

@testable import VitalHealthKit
@testable import VitalCore

class VitalHealthKitStorageTests: XCTestCase {
  
  override func tearDown() {
    VitalHealthKitStorage(storage: .debug).remove(key: "key")
  }

  func testDebugStorageRoundTripsDateExactly() {
    let storage = VitalBackStorage.debug
    let key = "date"
    let date = Date(timeIntervalSinceReferenceDate: 812_345_678.123_456_789)

    storage.storeDate(date, key)
    XCTAssertEqual(storage.readDate(key), date)

    storage.remove(key)
    XCTAssertNil(storage.readDate(key))
  }

  func testLiveStorageRoundTripsDateExactly() {
    let storage = VitalBackStorage.live
    let key = "date-\(UUID())"
    defer { storage.remove(key) }

    let date = Date(timeIntervalSinceReferenceDate: 812_345_678.123_456_789)
    storage.storeDate(date, key)
    XCTAssertEqual(storage.readDate(key), date)
  }

  func testLiveStorageReadsLegacyDate() throws {
    let storage = VitalBackStorage.live
    let key = "legacy-date-\(UUID())"
    defer { storage.remove(key) }

    let legacyInterval = 1_790_652_878.123_457
    storage.storeDouble(legacyInterval, key)
    let date = try XCTUnwrap(storage.readDate(key))
    XCTAssertEqual(date.timeIntervalSince1970, legacyInterval, accuracy: 0.000_001)

    storage.storeDouble(0, key)
    XCTAssertNil(storage.readDate(key))
  }

  func testAnchorStorage() throws {
    let storage = VitalHealthKitStorage(storage: .debug)
    let key = "key"
    let anchor = HKQueryAnchor(fromValue: 1)
    let date = Date(timeIntervalSinceReferenceDate: 812_345_678.123_456_789)
    
    XCTAssertNil(storage.read(key: key))
    storage.store(entity: .init(key: key, anchor: anchor, date: date, vitalAnchors: nil))
        
    let stored = storage.read(key: key)
    XCTAssertNotNil(stored?.anchor)
    XCTAssertEqual(stored?.date, date)
    XCTAssert(storage.isLegacyType(for: key) == true)
  }
  
  func testStorageRecreation() throws {
    let storage = VitalHealthKitStorage(storage: .debug)
    let key = "key"
    let anchor = HKQueryAnchor(fromValue: 1)
    
    storage.store(entity: .init(key: key, anchor: anchor, date: Date(), vitalAnchors: nil))

    let newStorage = VitalHealthKitStorage(storage: .debug)
    _ = newStorage.read(key: key)
    
    let storedAnchor = storage.read(key: key)?.anchor

    XCTAssertNotNil(storedAnchor)
    XCTAssert(storage.isLegacyType(for: key) == true)
  }
    
  func testNilDateStorage() throws {
    let storage = VitalHealthKitStorage(storage: .debug)
    let key = "key"
    
    let storedDate = storage.read(key: key)
    XCTAssertNil(storedDate)
    XCTAssert(storage.isFirstTimeSycingType(for: key) == true)
  }
  
  func testLegacy() throws {
    let storage = VitalHealthKitStorage(storage: .debug)
    let key = "key"
    
    storage.store(entity: .init(key: key, anchor: nil, date: Date(), vitalAnchors: nil))
    XCTAssert(storage.isLegacyType(for: key) == true)
    
    storage.remove(key: key)
    storage.store(entity: .init(key: key, anchor: nil, date: nil, vitalAnchors: []))
    XCTAssert(storage.isLegacyType(for: key) == false)
  }
}

