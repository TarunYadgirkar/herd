import CryptoKit
import Foundation
import os
import Security

// A Tailscale address only proves a device is on the tailnet. The key proves it is one the owner set up:
// every request to the stats server has to carry this Mac's key, and this Mac keeps the key of each Mac it watches.
enum RemoteKey {
    static let queryName = "key"
    private static let byteCount = 32
    static let length = 43
    private static let ownAccount = "sharing-key"
    private static let headerName = "authorization:"
    private static let scheme = "bearer "
    private static let lock = NSLock()

    // Only a key that was never made may be created. One that can't be read, such as after Deny on a Keychain prompt,
    // is still the key the owner's other devices use.
    static func own(in keychain: Keychain = Keychain()) -> String? {
        lock.withLock {
            let (saved, status) = keychain.read(ownAccount)
            guard status == errSecItemNotFound else { return saved }
            let key = generate()
            return keychain.add(key, account: ownAccount) ? key : nil
        }
    }

    static func reset(in keychain: Keychain = Keychain()) -> Bool {
        lock.withLock { keychain.save(generate(), account: ownAccount) }
    }

    static func remote(host: String, in keychain: Keychain = Keychain()) -> String? {
        keychain.read(remoteAccount(host)).value
    }

    static func saveRemote(_ key: String, host: String, in keychain: Keychain = Keychain()) -> Bool {
        keychain.save(key, account: remoteAccount(host))
    }

    // Keys are pasted by hand: a stray line break would end the Authorization header early, and a stray keystroke must not replace a saved key.
    static func cleaned(_ text: String) -> String? {
        let key = String(text.filter { !$0.isWhitespace })
        return key.count == length ? key : nil
    }

    static func generate() -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        precondition(SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes) == errSecSuccess)
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    // Comparing digests keeps the work the same whatever was sent, so timing gives away neither the key's length nor how much of a guess was right.
    static func matches(_ candidate: String, _ expected: String) -> Bool {
        let difference = zip(SHA256.hash(data: Data(candidate.utf8)), SHA256.hash(data: Data(expected.utf8)))
            .reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) }
        return difference == 0
    }

    // Herd sends the key as "Authorization: Bearer <key>". Shortcuts can't set headers easily, so it sends key=<key> in the address.
    static func presented(in request: String) -> String? {
        let lines = request.split(separator: "\r\n", omittingEmptySubsequences: false)
        if let header = lines.dropFirst().prefix(while: { !$0.isEmpty }).first(where: { $0.lowercased().hasPrefix(headerName) }) {
            let value = header.dropFirst(headerName.count).trimmingCharacters(in: .whitespaces)
            guard value.lowercased().hasPrefix(scheme) else { return nil }
            return value.dropFirst(scheme.count).trimmingCharacters(in: .whitespaces)
        }
        let parts = lines.first?.split(separator: " ") ?? []
        guard parts.count == 3 else { return nil }
        return URLComponents(string: String(parts[1]))?.queryItems?.first { $0.name == queryName }?.value
    }

    static func isAuthorized(_ request: String, key: String?) -> Bool {
        guard let key, !key.isEmpty else { return false }
        return matches(presented(in: request) ?? "", key)
    }

    private static func remoteAccount(_ host: String) -> String { "remote.\(host)" }
}

struct Keychain: Sendable {
    private static let service = "com.tarunyadgirkar.herd"
    private static let log = Logger(subsystem: service, category: "keychain")

    var copyMatching: @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = { SecItemCopyMatching($0, $1) }
    var addItem: @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = { SecItemAdd($0, $1) }
    var updateItem: @Sendable (CFDictionary, CFDictionary) -> OSStatus = { SecItemUpdate($0, $1) }

    private func query(_ account: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: Self.service, kSecAttrAccount: account]
    }

    func read(_ account: String) -> (value: String?, status: OSStatus) {
        var item: CFTypeRef?
        let query = query(account).merging([kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne]) { $1 }
        let status = copyMatching(query as CFDictionary, &item)
        if status != errSecSuccess && status != errSecItemNotFound { Self.log.error("Reading a key from the Keychain failed: \(status)") }
        return ((item as? Data).flatMap { String(data: $0, encoding: .utf8) }, status)
    }

    // Changed in place, because deleting the old key first would lose it if the new one can't be added.
    func save(_ value: String, account: String) -> Bool {
        let status = updateItem(query(account) as CFDictionary, [kSecValueData: Data(value.utf8)] as CFDictionary)
        return status == errSecItemNotFound ? add(value, account: account) : isSaved(status)
    }

    func add(_ value: String, account: String) -> Bool {
        let attributes = query(account).merging([
            kSecValueData: Data(value.utf8),
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]) { $1 }
        return isSaved(addItem(attributes as CFDictionary, nil))
    }

    private func isSaved(_ status: OSStatus) -> Bool {
        if status != errSecSuccess { Self.log.error("Saving a key to the Keychain failed: \(status)") }
        return status == errSecSuccess
    }
}
