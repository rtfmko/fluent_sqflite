import Flutter
import Security
import UIKit
import XCTest

class RunnerTests: XCTestCase {

  /// The Keychain item of the fluent_sqflite_background secrets store (made by the app on its first start): readable
  /// after the first unlock, never moved to another device, not synchronized through iCloud Keychain. Skipped when the
  /// app has not made the key yet (start the app once first).
  func testSecretsKeychainItemAttributes() throws {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: "fluent_sqflite_background",
      kSecAttrAccount as String: "fluent_secrets_key",
      kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
      kSecReturnAttributes as String: true,
      kSecMatchLimit as String: kSecMatchLimitAll,
    ]
    var result: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    if status == errSecItemNotFound { throw XCTSkip("no secrets key yet: start the app once first") }
    XCTAssertEqual(status, errSecSuccess)
    let items = try XCTUnwrap(result as? [[String: Any]])
    XCTAssertEqual(items.count, 1, "one key item")
    let attributes = items[0]
    let accessible = attributes[kSecAttrAccessible as String] as? String
    let synchronizable = (attributes[kSecAttrSynchronizable as String] as? NSNumber)?.boolValue ?? false
    print("fluent_secrets keychain item: accessible=\(accessible ?? "nil") synchronizable=\(synchronizable)")
    XCTAssertEqual(accessible, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
    XCTAssertFalse(synchronizable)
  }

}
