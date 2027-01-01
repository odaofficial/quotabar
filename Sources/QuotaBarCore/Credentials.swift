import Foundation
import CommonCrypto
import CryptoKit
import Security
import SQLite3

public struct ProviderCredential: Sendable {
    public let token: String
    public let accountID: String?
    public let userID: String?
    public let planLabel: String?
    public init(token: String, accountID: String? = nil, userID: String? = nil, planLabel: String? = nil) {
        self.token = token; self.accountID = accountID; self.userID = userID; self.planLabel = planLabel
    }
    public var identity: String {
        if let accountID { return accountID }
        if let userID { return userID }
        return SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

public enum CredentialParser {
    private static func object(_ data: Data) throws -> [String: Any] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw ProviderError.disconnected("Credential file is unreadable. Sign in through the provider app.") }
        return json
    }
    private static func nonempty(_ value: Any?) -> String? {
        guard let string = value as? String, !string.isEmpty else { return nil }
        return string
    }
    private static func expiry(_ value: Any?) -> Date? {
        if let n = value as? NSNumber { return Date(timeIntervalSince1970: n.doubleValue > 1e11 ? n.doubleValue / 1000 : n.doubleValue) }
        if let s = value as? String {
            if let n = Double(s) { return Date(timeIntervalSince1970: n > 1e11 ? n / 1000 : n) }
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return formatter.date(from: s) ?? ISO8601DateFormatter().date(from: s)
        }
        return nil
    }
    public static func codex(_ data: Data) throws -> ProviderCredential {
        let json = try object(data)
        guard let tokens = json["tokens"] as? [String: Any], let token = nonempty(tokens["access_token"]) else {
            throw ProviderError.disconnected("Run codex login in Terminal, then refresh.")
        }
        return .init(token: token, accountID: nonempty(tokens["account_id"]))
    }
    public static func claude(_ data: Data, now: Date) throws -> ProviderCredential {
        let json = try object(data)
        guard let oauth = json["claudeAiOauth"] as? [String: Any], let token = nonempty(oauth["accessToken"]) else {
            throw ProviderError.disconnected("Run claude auth login in Terminal, then refresh.")
        }
        if let expires = expiry(oauth["expiresAt"]), expires <= now { throw ProviderError.expired }
        return .init(token: token, planLabel: claudePlan(oauth))
    }
    private static func claudePlan(_ oauth: [String: Any]) -> String? {
        let subscription = nonempty(oauth["subscriptionType"])?.lowercased()
        let tier = nonempty(oauth["rateLimitTier"])?.lowercased()
        switch subscription {
        case "max":
            switch tier {
            case "default_claude_max_20x": return "Max (20x)"
            case "default_claude_max_5x": return "Max (5x)"
            default: return "Max"
            }
        case "pro": return "Pro"
        default: return nil
        }
    }
    /// Picks the sign-in to use from the desktop app's decrypted token cache. Keys are
    /// `[acct:<account>|]<client>:<organization>:<api host>:<scopes>`.
    public static func claudeDesktop(_ entries: [String: Any], accountID: String?, now: Date) throws -> ProviderCredential {
        var expired = false
        var best: (expires: Date, token: String, plan: String?)?
        for (key, value) in entries.sorted(by: { $0.key < $1.key }) {
            // Only tokens issued for the host they are sent to, with the scope the usage endpoint needs.
            guard key.contains(":https://api.anthropic.com:"), key.contains("user:profile"),
                  let entry = value as? [String: Any], let token = nonempty(entry["token"]) else { continue }
            if key.hasPrefix("acct:"), let accountID,
               !key.lowercased().hasPrefix("acct:\(accountID.lowercased())|") { continue }
            let expires = expiry(entry["expiresAt"]) ?? .distantFuture
            guard expires > now else { expired = true; continue }
            if best == nil || expires > best!.expires { best = (expires, token, claudePlan(entry)) }
        }
        guard let best else {
            if expired { throw ProviderError.expired }
            throw ProviderError.disconnected("Sign in to this Claude desktop profile, then refresh.")
        }
        return .init(token: best.token, accountID: accountID, planLabel: best.plan)
    }
    /// `config.json` of a desktop profile: the account it is signed in to and its encrypted token caches.
    public static func claudeDesktopConfig(_ data: Data) throws -> (accountID: String?, caches: [String]) {
        let json = try object(data)
        // Older cache first, so that the newer one wins when both hold the same entry.
        let caches = ["oauth:tokenCache", "oauth:tokenCacheV2"].compactMap { nonempty(json[$0]) }
        guard !caches.isEmpty else { throw ProviderError.disconnected("Sign in to this Claude desktop profile, then refresh.") }
        return (nonempty(json["lastKnownAccountUuid"]), caches)
    }
    public static func cursor(_ token: String, now: Date) throws -> ProviderCredential {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { throw ProviderError.disconnected("Sign in to the Cursor app, then refresh.") }
        var base64 = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        guard let data = Data(base64Encoded: base64), let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sub = nonempty(json["sub"]), let userID = sub.split(separator: "|", omittingEmptySubsequences: false).last, !userID.isEmpty else {
            throw ProviderError.disconnected("Sign in to the Cursor app, then refresh.")
        }
        if let expires = expiry(json["exp"]), expires <= now { throw ProviderError.expired }
        return .init(token: token, userID: String(userID))
    }
    public static func grok(_ data: Data, now: Date) throws -> ProviderCredential {
        let json = try object(data)
        let entries = json.filter { $0.key.hasPrefix("https://auth.x.ai::") }.compactMap { _, value -> ProviderCredential? in
            guard let entry = value as? [String: Any], let token = nonempty(entry["key"]), let userID = nonempty(entry["user_id"]) else { return nil }
            if let expires = expiry(entry["expires_at"]), expires <= now { return nil }
            return .init(token: token, userID: userID)
        }
        if entries.count > 1 { throw ProviderError.ambiguousAccount }
        guard let entry = entries.first else { throw ProviderError.disconnected("Run grok login in Terminal, then refresh.") }
        return entry
    }
}

/// Electron's `safeStorage` on macOS: "v10" followed by AES-128-CBC, keyed from a Keychain password.
public enum SafeStorage {
    public static func decrypt(_ base64: String, password: Data) throws -> Data {
        let unreadable = ProviderError.disconnected("This profile's sign-in could not be read.")
        guard let blob = Data(base64Encoded: base64), blob.starts(with: Data("v10".utf8)), !password.isEmpty else { throw unreadable }
        let cipher = Data(blob.dropFirst(3))
        let salt = Array("saltysalt".utf8)
        var key = [UInt8](repeating: 0, count: kCCKeySizeAES128)
        let derived = password.withUnsafeBytes { raw in
            CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), raw.bindMemory(to: CChar.self).baseAddress, password.count,
                                 salt, salt.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1), 1003, &key, key.count)
        }
        guard derived == kCCSuccess else { throw unreadable }
        let iv = [UInt8](repeating: 0x20, count: kCCBlockSizeAES128)
        var output = [UInt8](repeating: 0, count: cipher.count + kCCBlockSizeAES128)
        var length = 0
        let status = cipher.withUnsafeBytes { raw in
            CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                    key, key.count, iv, raw.baseAddress, cipher.count, &output, output.count, &length)
        }
        guard status == kCCSuccess else { throw unreadable }
        return Data(output.prefix(length))
    }
}

/// The desktop app's encryption password, one Keychain item shared by all profiles.
/// Kept in memory after approval so that one "Allow" covers every profile until quit.
private final class DesktopKeychain: @unchecked Sendable {
    static let shared = DesktopKeychain()
    private let lock = NSLock()
    private var cached: Data?

    func password(allowPrompt: Bool) throws -> Data {
        lock.lock(); defer { lock.unlock() }
        if let cached { return cached }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "Claude Safe Storage",
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseAuthenticationUI as String: allowPrompt ? kSecUseAuthenticationUIAllow : kSecUseAuthenticationUIFail
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if [errSecInteractionNotAllowed, errSecUserCanceled, errSecAuthFailed].contains(status) { throw ProviderError.keychainPermission }
        guard status == errSecSuccess, let data = result as? Data else {
            throw ProviderError.disconnected("The Claude desktop app's Keychain item was not found.")
        }
        cached = data
        return data
    }
}

public enum CredentialReader {
    private static var home: URL { FileManager.default.homeDirectoryForCurrentUser }
    private static func read(_ path: URL) throws -> Data {
        guard let data = try? Data(contentsOf: path, options: .mappedIfSafe), data.count <= 1_048_576 else {
            throw ProviderError.disconnected("Sign in through the provider app, then refresh.")
        }
        return data
    }
    private static func claudeDesktop(_ provider: Provider, allowKeychainPrompt: Bool) throws -> ProviderCredential {
        guard let folder = provider.desktopProfile else {
            throw ProviderError.disconnected("Set this Claude profile's folder, then refresh.")
        }
        let expanded = (folder as NSString).expandingTildeInPath
        let root = expanded.hasPrefix("/") ? URL(fileURLWithPath: expanded, isDirectory: true)
            : home.appendingPathComponent("Library/Application Support", isDirectory: true).appendingPathComponent(expanded, isDirectory: true)
        let config = try CredentialParser.claudeDesktopConfig(read(root.appendingPathComponent("config.json")))
        let password = try DesktopKeychain.shared.password(allowPrompt: allowKeychainPrompt)
        var entries: [String: Any] = [:]
        for cache in config.caches {
            let plain = try SafeStorage.decrypt(cache, password: password)
            guard let decoded = try? JSONSerialization.jsonObject(with: plain) as? [String: Any] else {
                throw ProviderError.disconnected("This profile's sign-in could not be read.")
            }
            entries.merge(decoded) { _, newer in newer }
        }
        return try CredentialParser.claudeDesktop(entries, accountID: config.accountID, now: .now)
    }
    public static func load(_ provider: Provider, allowKeychainPrompt: Bool = false) throws -> ProviderCredential {
        let environment = ProcessInfo.processInfo.environment
        switch provider {
        case .codex:
            // When CODEX_HOME points at the second account, the main slot reads the default home instead.
            let second = UserDefaults.standard.string(forKey: "codexHome.codex2").map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath).standardizedFileURL.path }
            let root = environment["CODEX_HOME"]
                .map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) }
                .flatMap { $0.standardizedFileURL.path == second ? nil : $0 } ?? home.appendingPathComponent(".codex", isDirectory: true)
            return try CredentialParser.codex(read(root.appendingPathComponent("auth.json")))
        case .codex2:
            guard let path = UserDefaults.standard.string(forKey: "codexHome.codex2"), !path.isEmpty else {
                throw ProviderError.disconnected("Set the second account's CODEX_HOME folder, then refresh.")
            }
            let root = URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
            return try CredentialParser.codex(read(root.appendingPathComponent("auth.json")))
        case .claudeDesktop1, .claudeDesktop2, .claudeDesktop3, .claudeDesktop4:
            return try claudeDesktop(provider, allowKeychainPrompt: allowKeychainPrompt)
        case .claude:
            let root = environment["CLAUDE_CONFIG_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? home.appendingPathComponent(".claude", isDirectory: true)
            if let data = try? Data(contentsOf: root.appendingPathComponent(".credentials.json"), options: .mappedIfSafe), data.count <= 1_048_576 {
                if let credential = try? CredentialParser.claude(data, now: .now) { return credential }
            }
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "Claude Code-credentials",
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne,
                kSecUseAuthenticationUI as String: allowKeychainPrompt ? kSecUseAuthenticationUIAllow : kSecUseAuthenticationUIFail
            ]
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecInteractionNotAllowed { throw ProviderError.keychainPermission }
            guard status == errSecSuccess, let data = result as? Data else {
                throw ProviderError.disconnected("Run claude auth login, or choose Connect to allow Keychain access.")
            }
            return try CredentialParser.claude(data, now: .now)
        case .cursor:
            let path = home.appendingPathComponent("Library/Application Support/Cursor/User/globalStorage/state.vscdb").path
            var db: OpaquePointer?
            guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let db else {
                if db != nil { sqlite3_close(db) }
                throw ProviderError.disconnected("Sign in to the Cursor app, then refresh.")
            }
            defer { sqlite3_close(db) }
            sqlite3_busy_timeout(db, 1000)
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT value FROM ItemTable WHERE key = ? LIMIT 1", -1, &statement, nil) == SQLITE_OK else {
                throw ProviderError.disconnected("Cursor session is unavailable. Sign in to Cursor, then refresh.")
            }
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_text(statement, 1, "cursorAuth/accessToken", -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            guard sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else {
                throw ProviderError.disconnected("Sign in to the Cursor app, then refresh.")
            }
            let raw = String(cString: text)
            let token: String
            if raw.first == "\"", let decoded = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? String { token = decoded }
            else { token = raw }
            return try CredentialParser.cursor(token, now: .now)
        case .grok:
            let root = environment["GROK_HOME"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? home.appendingPathComponent(".grok", isDirectory: true)
            return try CredentialParser.grok(read(root.appendingPathComponent("auth.json")), now: .now)
        }
    }
}
