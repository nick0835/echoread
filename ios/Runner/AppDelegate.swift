import Flutter
import Security
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    guard let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "JustListenKeychainPlugin") else {
      preconditionFailure("Unable to register the Keychain plugin")
    }
    JustListenKeychainPlugin.register(with: registrar)
  }
}

private final class JustListenKeychainPlugin: NSObject, FlutterPlugin {
  private static let service = Bundle.main.bundleIdentifier ?? "com.justlisten"

  static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: "com.justlisten/keychain",
      binaryMessenger: registrar.messenger()
    )
    let instance = JustListenKeychainPlugin()
    registrar.addMethodCallDelegate(instance, channel: channel)
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "read":
      guard let key = call.arguments as? String else {
        result(FlutterError(code: "invalid_key", message: "A key is required", details: nil))
        return
      }
      var query = baseQuery(for: key)
      query[kSecReturnData as String] = true
      query[kSecMatchLimit as String] = kSecMatchLimitOne
      var item: CFTypeRef?
      let status = SecItemCopyMatching(query as CFDictionary, &item)
      if status == errSecItemNotFound {
        result(nil)
      } else if status == errSecSuccess,
                let data = item as? Data,
                let value = String(data: data, encoding: .utf8) {
        result(value)
      } else {
        result(keychainError(status))
      }

    case "write":
      guard
        let arguments = call.arguments as? [String: String],
        let key = arguments["key"],
        let value = arguments["value"]
      else {
        result(FlutterError(code: "invalid_arguments", message: "A key and value are required", details: nil))
        return
      }
      let query = baseQuery(for: key)
      let attributes: [String: Any] = [kSecValueData as String: Data(value.utf8)]
      var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
      if status == errSecItemNotFound {
        var item = query
        item.merge(attributes) { _, newValue in newValue }
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        status = SecItemAdd(item as CFDictionary, nil)
      }
      result(status == errSecSuccess ? nil : keychainError(status))

    case "delete":
      guard let key = call.arguments as? String else {
        result(FlutterError(code: "invalid_key", message: "A key is required", details: nil))
        return
      }
      let status = SecItemDelete(baseQuery(for: key) as CFDictionary)
      result(status == errSecSuccess || status == errSecItemNotFound ? nil : keychainError(status))

    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func baseQuery(for key: String) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: Self.service,
      kSecAttrAccount as String: key,
    ]
  }

  private func keychainError(_ status: OSStatus) -> FlutterError {
    FlutterError(code: "keychain_error", message: "Keychain operation failed", details: status)
  }
}
