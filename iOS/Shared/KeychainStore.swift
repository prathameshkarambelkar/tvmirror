import Foundation
import Security

/// A tiny key-value store in a keychain access group shared by the app and the broadcast
/// extension. Free Apple IDs (Personal Teams) can't use App Groups, but their signing
/// profiles do allow keychain groups within the team, so this works for everyone.
final class KeychainStore: @unchecked Sendable {
    private let service = "TVMirror.shared"
    private let group: String?

    /// The access group from Info.plist (`$(AppIdentifierPrefix)…`); nil if not set up.
    init() {
        let g = Bundle.main.object(forInfoDictionaryKey: "TVMKeychainGroup") as? String ?? ""
        // Unexpanded or prefix-less (e.g. unsigned builds): fall back to the app's own keychain.
        group = g.isEmpty || g.contains("$(") || g.hasPrefix(".") ? nil : g
    }

    private func query(_ key: String) -> [CFString: Any] {
        var q: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: key,
        ]
        if let group { q[kSecAttrAccessGroup] = group }
        return q
    }

    func data(_ key: String) -> Data? {
        var q = query(key)
        q[kSecReturnData] = true
        q[kSecMatchLimit] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess else { return nil }
        return out as? Data
    }

    @discardableResult
    func set(_ data: Data?, _ key: String) -> OSStatus {
        guard let data else { return SecItemDelete(query(key) as CFDictionary) }
        let update: [CFString: Any] = [kSecValueData: data]
        var status = SecItemUpdate(query(key) as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var add = query(key)
            add[kSecValueData] = data
            // Readable by the extension while the screen is locked, after the first unlock.
            add[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(add as CFDictionary, nil)
        }
        return status
    }

    /// True when the shared access group works (so the extension can read what the app writes).
    var isShared: Bool {
        guard group != nil else { return false }
        let status = set(Data("ok".utf8), "probe")
        return status == errSecSuccess && data("probe") != nil
    }
}
