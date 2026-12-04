import Foundation
import Security

public struct Keychain {
  var set: (Data, String) throws -> Void
  var get: (String) throws -> Data?
  var clean: (String) throws -> Void

  public static var live: Keychain {
    let keychain: KeychainSwift = .init(keyPrefix: "vital_secure_storage_")
    // Keep each operation paired with its result code when status reads race with writes.
    let lock = NSLock()
    
    return .init { data, key in
      try lock.withLock {
        guard keychain.set(data, forKey: key, withAccess: .accessibleAfterFirstUnlock) else {
          if keychain.lastResultCode == errSecInteractionNotAllowed {
            throw VitalKeychainError.interactionNotAllowed
          }
          throw VitalKeychainError.otherError(keychain.lastResultCode)
        }
      }
    } get: { key in
      try lock.withLock { try keychain.getData(key) }
    } clean: { key in
      try lock.withLock {
        guard keychain.delete(key) || keychain.lastResultCode == errSecItemNotFound else {
          if keychain.lastResultCode == errSecInteractionNotAllowed {
            throw VitalKeychainError.interactionNotAllowed
          }
          throw VitalKeychainError.otherError(keychain.lastResultCode)
        }
      }
    }
  }
  
  static var debug: Keychain {
    var storage: [String: Data] = [:]
    
    return .init { data, key in
      storage[key] = data
    } get: { key in
      storage[key]
    } clean: { key in
      storage.removeValue(forKey: key)
    }
  }
}

public class VitalSecureStorage: @unchecked Sendable {
  
  private let keychain: Keychain
  private let encoder: JSONEncoder
  private let decoder: JSONDecoder
  
  public init(keychain: Keychain) {
    self.keychain = keychain
    self.encoder = .init()
    self.decoder = .init()
  }

  public func set<T: Encodable>(value: T, key: String) throws {
    let data = try encoder.encode(value)
    try keychain.set(data, key)
  }
  
  public func get<T: Decodable>(key: String) throws -> T? {
    guard let value: Data = try keychain.get(key) else {
      return nil
    }
    
    return try decoder.decode(T.self, from: value)
  }
  
  public func clean(key: String) {
    try? keychain.clean(key)
  }

  internal func remove(key: String) throws {
    try keychain.clean(key)
  }
}

