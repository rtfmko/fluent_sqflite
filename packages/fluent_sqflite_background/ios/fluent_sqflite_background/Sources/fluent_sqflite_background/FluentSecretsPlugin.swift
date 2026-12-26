// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

import Flutter
import Foundation
import Network
import Security

/// The native side of the fluent_sqflite_background secrets store on iOS.
///
/// Keeps one 32-byte key in the Keychain (`AfterFirstUnlockThisDeviceOnly`: a background task reads it on a locked
/// phone after the first unlock; it never moves to another device); the store key is wrapped with it in Dart. Gives
/// the store a directory in Application Support that is excluded from backups and readable after the first unlock.
///
/// Errors: `locked` / `unavailable` are passing failures (the store tries again); a missing item is `nil`.
public class FluentSecretsPlugin: NSObject, FlutterPlugin {
  private static let service = "fluent_sqflite_background"
  private static let account = "fluent_secrets_key"
  private let queue = DispatchQueue(label: "fluent_sqflite_background.secrets")

  public static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(name: "fluent_sqflite_background/secrets", binaryMessenger: registrar.messenger())
    let plugin = FluentSecretsPlugin()
    registrar.addMethodCallDelegate(plugin, channel: channel)
    let network = FlutterMethodChannel(name: "fluent_sqflite_background/network", binaryMessenger: registrar.messenger())
    network.setMethodCallHandler { call, result in plugin.handleNetwork(call, result: result) }
  }

  /// `unmetered`: whether the current path costs nothing (not cellular or a hotspot, not in Low Data Mode).
  private func handleNetwork(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard call.method == "unmetered" else { return result(FlutterMethodNotImplemented) }
    let monitor = NWPathMonitor()
    var answered = false // updates queued before the cancel may still arrive
    monitor.pathUpdateHandler = { path in
      if answered { return }
      answered = true
      monitor.cancel()
      let free = path.status == .satisfied && !path.isExpensive && !path.isConstrained
      DispatchQueue.main.async { result(free) }
    }
    monitor.start(queue: queue)
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any]
    queue.async {
      let answer: Any?
      switch call.method {
      case "directory": answer = Self.directory()
      case "readKey": answer = Self.readKey()
      case "storeKey": answer = Self.storeKey((args?["key"] as? FlutterStandardTypedData)?.data)
      case "deleteKey": answer = Self.deleteKey()
      default: answer = FlutterMethodNotImplemented
      }
      DispatchQueue.main.async { result(answer) }
    }
  }

  private static func query() -> [String: Any] {
    [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
  }

  private static func failure(_ status: OSStatus, _ what: String) -> FlutterError {
    let code = status == errSecInteractionNotAllowed ? "locked" : "unavailable"
    return FlutterError(code: code, message: "Keychain \(what) failed (\(status))", details: nil)
  }

  private static func readKey() -> Any? {
    var q = query()
    q[kSecReturnData as String] = true
    q[kSecMatchLimit as String] = kSecMatchLimitOne
    var item: CFTypeRef?
    let status = SecItemCopyMatching(q as CFDictionary, &item)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let data = item as? Data else { return failure(status, "read") }
    // The key bytes are not cleared here: `Data` from the Keychain and the codec's copy are immutable buffers Swift
    // frees on its own (unlike Android, where the channel's byte arrays are filled with zeros after the answer).
    return FlutterStandardTypedData(bytes: data)
  }

  private static func storeKey(_ key: Data?) -> Any? {
    guard let key = key else { return FlutterError(code: "unavailable", message: "no key given", details: nil) }
    var add = query()
    add[kSecValueData as String] = key
    add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    // Never replaces a key that is there: the store asks for a new key only after a read found none, so an item that
    // exists means that read missed it; replacing it would lose every secret. Passing: the next call reads it.
    let status = SecItemAdd(add as CFDictionary, nil)
    if status == errSecDuplicateItem {
      return FlutterError(code: "unavailable", message: "Keychain write found a key already there", details: nil)
    }
    return status == errSecSuccess ? nil : failure(status, "write")
  }

  private static func deleteKey() -> Any? {
    let status = SecItemDelete(query() as CFDictionary)
    return status == errSecSuccess || status == errSecItemNotFound ? nil : failure(status, "delete")
  }

  /// The store's directory. Its protection class and the backup exclusion are set when it is made (changing them on
  /// a locked phone could fail); a failure there is not fatal (the path is still given: another place would split the
  /// store), the exclusion is tried again on the next start.
  private static func directory() -> Any? {
    do {
      let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
      var dir = support.appendingPathComponent("fluent_secrets", isDirectory: true)
      if !FileManager.default.fileExists(atPath: dir.path) {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
      }
      if (try? dir.resourceValues(forKeys: [.isExcludedFromBackupKey]))?.isExcludedFromBackup != true {
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
      }
      return dir.path
    } catch {
      return FlutterError(code: "unavailable", message: "no directory for the secrets store: \(error.localizedDescription)", details: nil)
    }
  }
}
