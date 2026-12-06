import Foundation
import Security

/// Secure API key storage backed by the macOS Keychain.
///
/// Safety contract — **this app never deletes Keychain items, period.**
/// There is no `SecItemDelete` anywhere in the codebase:
/// - `set` writes via `SecItemUpdate` (in-place) or `SecItemAdd` when the item
///   doesn't exist yet — never delete-then-recreate.
/// - "Remove" in Settings calls `deactivate`, which only sets a local
///   UserDefaults flag: the app stops *using* the key, the Keychain item itself
///   is left untouched. Saving a key again clears the flag and resumes use.
/// - `get`/`has` are read-only.
/// Every query is scoped to one exact kSecClassGenericPassword service+account
/// pair, so no operation can ever match another app's or account's items.
///
/// Prompt discipline: macOS asks the user for permission whenever a build it
/// hasn't seen before reads a key's SECRET (an ad-hoc-signed app is a "new"
/// app after every rebuild). So the secret is read only when a request is
/// actually about to use it, and at most once per launch (`cache`); everything
/// the UI needs — "is a key configured?" — goes through `has`, which asks only
/// whether the item exists and never triggers a prompt.
enum Keychain {
    private static let service = "com.zikai.voxkit"

    private static func disabledKey(_ account: String) -> String { "keychain.disabled.\(account)" }

    /// Secrets already read this launch (account → key), so each key costs at
    /// most one Keychain read — and one permission prompt — per run.
    private static var cache: [String: String] = [:]
    private static let cacheLock = NSLock()

    private static func cached(_ account: String) -> String? {
        cacheLock.lock(); defer { cacheLock.unlock() }
        return cache[account]
    }

    private static func remember(_ value: String?, account: String) {
        cacheLock.lock(); defer { cacheLock.unlock() }
        cache[account] = value
    }

    private static func baseQuery(service: String, account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    @discardableResult
    static func set(_ value: String, account: String) -> Bool {
        guard let data = value.data(using: .utf8) else { return false }
        UserDefaults.standard.removeObject(forKey: disabledKey(account))   // re-enable
        let query = baseQuery(service: service, account: account)
        let status = SecItemUpdate(query as CFDictionary,
                                   [kSecValueData as String: data] as CFDictionary)
        var saved = status == errSecSuccess
        if status == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = data
            saved = SecItemAdd(add as CFDictionary, nil) == errSecSuccess
        }
        if saved { remember(value, account: account) }
        return saved
    }

    static func get(account: String) -> String? {
        // A deactivated account reads as "no key" without touching the Keychain
        guard !UserDefaults.standard.bool(forKey: disabledKey(account)) else { return nil }
        if let value = cached(account) { return value }
        if let value = read(service: service, account: account) {
            remember(value, account: account)
            return value
        }
        return nil
    }

    private static func read(service: String, account: String) -> String? {
        var query = baseQuery(service: service, account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// "Remove" in Settings: the app stops using this key. The Keychain item is
    /// NOT deleted — the user can still see/recover it in Keychain Access, and
    /// saving a key for this account re-enables it.
    static func deactivate(account: String) {
        UserDefaults.standard.set(true, forKey: disabledKey(account))
        remember(nil, account: account)
    }

    /// Whether a key is configured for this account. Checks existence only — it
    /// never reads the secret, so it never raises a Keychain permission prompt.
    /// This is what every status chip and "is it set up?" check must use.
    static func has(account: String) -> Bool {
        guard !UserDefaults.standard.bool(forKey: disabledKey(account)) else { return false }
        if cached(account) != nil { return true }
        return exists(service: service, account: account)
    }

    /// Attribute-only lookup: asks whether the item is there without asking for
    /// its data, which is the part macOS guards with a prompt.
    private static func exists(service: String, account: String) -> Bool {
        var query = baseQuery(service: service, account: account)
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        return SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess
    }

    /// Read-only existence probe of the underlying item, ignoring the disabled
    /// flag — lets the self-test verify that deactivation left the item intact.
    static func itemExists(account: String) -> Bool {
        exists(service: service, account: account)
    }
}
