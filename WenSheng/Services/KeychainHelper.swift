import Foundation
import Security

enum KeychainHelper {
    private static let service = "com.wensheng.app.apikeys"
    private static let lock = NSLock()

    private static var fallbackFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)
        return appSupport.appendingPathComponent(".ws_secure_keys.json")
    }

    static func save(_ value: String, for key: String) {
        lock.lock()
        defer { lock.unlock() }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]
        SecItemDelete(query as CFDictionary)

        guard !value.isEmpty else {
            removeFallbackKeyLocked(for: key)
            return
        }

        var newItem = query
        newItem[kSecValueData as String] = Data(value.utf8)
        newItem[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let addStatus = SecItemAdd(newItem as CFDictionary, nil)

        // 自签/巨魔等未携带 keychain entitlement 的包会返回 errSecMissingEntitlement (-34018)，
        // 自动写入受沙盒保护的本地兜底存储，确保 API Key 不会静默丢失。
        if addStatus == errSecSuccess, !readFromKeychainLocked(for: key).isEmpty {
            removeFallbackKeyLocked(for: key)
        } else {
            saveFallbackKeyLocked(value, for: key)
        }
    }

    static func read(for key: String) -> String {
        lock.lock()
        defer { lock.unlock() }

        let kc = readFromKeychainLocked(for: key)
        if !kc.isEmpty {
            return kc
        }
        return readFallbackLocked()[key] ?? ""
    }

    private static func readFromKeychainLocked(for key: String) -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    private static func readFallbackLocked() -> [String: String] {
        guard let data = try? Data(contentsOf: fallbackFileURL),
              let dict = try? JSONDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        return dict
    }

    private static func saveFallbackKeyLocked(_ value: String, for key: String) {
        var dict = readFallbackLocked()
        dict[key] = value
        writeFallbackLocked(dict)
    }

    private static func removeFallbackKeyLocked(for key: String) {
        var dict = readFallbackLocked()
        guard dict.removeValue(forKey: key) != nil else { return }
        writeFallbackLocked(dict)
    }

    private static func writeFallbackLocked(_ dict: [String: String]) {
        guard let data = try? JSONEncoder().encode(dict) else { return }
        var url = fallbackFileURL
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        try? url.setResourceValues(resourceValues)
    }
}
