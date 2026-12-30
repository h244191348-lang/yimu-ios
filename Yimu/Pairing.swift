// 台式机地址与密钥的保存。密钥放钥匙串，地址放偏好设置。
import Foundation
import Security

struct Pairing {
    static let keyService = "com.localsub.yimu"
    static let account = "desktop-token"

    static var shared = Pairing()

    var host: String
    var token: String

    private init() {
        host = UserDefaults.standard.string(forKey: "desktopHost") ?? "192.168.31.106"
        token = (try? Keychain.read(account: Pairing.account)) ?? ""
    }

    var isReady: Bool { !host.isEmpty && !token.isEmpty }

    func save() {
        UserDefaults.standard.set(host, forKey: "desktopHost")
        try? Keychain.write(token, account: Pairing.account)
    }
}

enum Keychain {
    static func write(_ value: String, account: String) throws {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Pairing.keyService,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw NSError(domain: "keychain", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "密钥保存失败"])
        }
    }

    static func read(account: String) throws -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Pairing.keyService,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess,
              let data = item as? Data,
              let text = String(data: data, encoding: .utf8) else {
            throw NSError(domain: "keychain", code: Int(status))
        }
        return text
    }
}
