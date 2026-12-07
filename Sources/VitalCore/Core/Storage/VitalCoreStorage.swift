import Foundation

public struct VitalBackStorage {
  public var isConnectedSourceStored: (String, Provider.Slug) -> Bool
  public var storeConnectedSource: (String, Provider.Slug) -> Void
  
  public var flagResource: (VitalResource) -> Void
  public var isResourceFlagged: (VitalResource) -> Bool

  public var store: (Data, String) -> Void
  public var read: (String) -> Data?

  public var storeDouble: (Double, String) -> Void
  public var readDouble: (String) -> Double?

  public var storeDate: (Date, String) -> Void
  public var readDate: (String) -> Date?
  
  public var remove: (String) -> Void
  
  public var clean: () -> Void

  public var dump: () -> [String: Any?]
  
  public static let live: VitalBackStorage = {
    let suiteName = "tryVital"
    let defaults = UserDefaults(suiteName: suiteName)!

    return userDefaults(
      defaults,
      suiteName: suiteName,
      deferredClean: DeferredDefaultsClean(userDefaults: defaults, suiteName: suiteName)
    )
  }()

  /// Every access first repeats a clear that was made before first unlock, if any.
  internal static func userDefaults(
    _ userDefaults: UserDefaults,
    suiteName: String,
    deferredClean: DeferredDefaultsClean
  ) -> VitalBackStorage {
    let defaultValue: [String: String] = [:]
    userDefaults.register(defaults: defaultValue)
    
    let generateKey: (String, Provider.Slug) -> String = { userId, provider in
      return "\(userId)-\(provider.rawValue)"
    }
    
    return .init { userId, provider in
      deferredClean.performIfNeeded()
      let key = generateKey(userId, provider)
      return userDefaults.bool(forKey: key)

    } storeConnectedSource: { userId, provider in
      deferredClean.performIfNeeded()
      let key = generateKey(userId, provider)
      userDefaults.set(true, forKey: key)

    } flagResource: { resource in
      deferredClean.performIfNeeded()
      userDefaults.set(true, forKey: resource.storageWriteKey)

    } isResourceFlagged: { resource in
      deferredClean.performIfNeeded()
      let keys = resource.storageReadKeys
      return keys.contains(where: userDefaults.bool(forKey:))

    } store: { data, key in
      deferredClean.performIfNeeded()
      userDefaults.set(data, forKey: key)
    } read: { key in
      deferredClean.performIfNeeded()
      return userDefaults.data(forKey: key)
    } storeDouble: { value, key in
      deferredClean.performIfNeeded()
      userDefaults.set(value, forKey: key)
    } readDouble: { key in
      deferredClean.performIfNeeded()
      return userDefaults.double(forKey: key)
    } storeDate: { date, key in
      deferredClean.performIfNeeded()
      // Use Date's native reference interval for a bit-exact round trip. Adding the 1970
      // offset can lose the last bit, and historical cursors compare dates exactly with HealthKit.
      let bits = date.timeIntervalSinceReferenceDate.bitPattern.littleEndian
      let data = withUnsafeBytes(of: bits) { Data($0) }
      userDefaults.set(data, forKey: key)
    } readDate: { key in
      deferredClean.performIfNeeded()
      if let data = userDefaults.data(forKey: key) {
        guard data.count == MemoryLayout<UInt64>.size else {
          return nil
        }

        let bits = data.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
        let interval = Double(bitPattern: UInt64(littleEndian: bits))
        return Date(timeIntervalSinceReferenceDate: interval)
      }

      // Keep reading legacy 1970-epoch doubles until the next write replaces them.
      let value = userDefaults.double(forKey: key)
      guard value != 0 else {
        return nil
      }

      return Date(timeIntervalSince1970: value)
    } remove: { key in
      deferredClean.performIfNeeded()
      userDefaults.removeObject(forKey: key)
    } clean: {
      deferredClean.clean()
    } dump: {
      deferredClean.performIfNeeded()
      return userDefaults.persistentDomain(forName: suiteName) ?? [:]
    }
  }

  public static var debug: VitalBackStorage {
    
    var storage: [String: Bool] = [:]
    var dataStorage: [String: Data] = [:]
    var doubleStorage: [String: Double] = [:]
    var dateStorage: [String: Date] = [:]

    let generateKey: (String, Provider.Slug) -> String = { userId, provider in
      return "\(userId)-\(provider.rawValue)"
    }
    
    return .init { userId, provider in
      let key = generateKey(userId, provider)
      return storage[key] != nil
    } storeConnectedSource: { userId, provider in
      let key = generateKey(userId, provider)
      storage[key] = true
    } flagResource: { resource in
      storage[resource.storageWriteKey] = true
    } isResourceFlagged: { resource in
      return resource.storageReadKeys.contains { storage[$0] == true }
    } store: { data, key in
      dataStorage[key] = data
    } read: { key in
      return dataStorage[key]
    } storeDouble: { value, key in
      doubleStorage[key] = value
    } readDouble: { key in
      doubleStorage[key]
    } storeDate: { date, key in
      dateStorage[key] = date
    } readDate: { key in
      dateStorage[key]
    } remove: { key in
      storage.removeValue(forKey: key)
      dataStorage.removeValue(forKey: key)
      doubleStorage.removeValue(forKey: key)
      dateStorage.removeValue(forKey: key)
    } clean: {
      storage = [:]
      dataStorage = [:]
      doubleStorage = [:]
      dateStorage = [:]
    } dump: {
      var values: [String: Any?] = dataStorage.mapValues { $0 }
      for (key, value) in doubleStorage { values[key] = value }
      for (key, value) in dateStorage { values[key] = value }
      return values
    }
  }
}

public class VitalCoreStorage {
  private let storage: VitalBackStorage
  
  init(storage: VitalBackStorage) {
    self.storage = storage
  }
  
  func storeConnectedSource(for userId: String, with provider: Provider.Slug) {
    storage.storeConnectedSource(userId, provider)
  }
  
  func isConnectedSourceStored(for userId: String, with provider: Provider.Slug) -> Bool {
    return storage.isConnectedSourceStored(userId, provider)
  }
  
  func clean() -> Void {
    return storage.clean()
  }
}
