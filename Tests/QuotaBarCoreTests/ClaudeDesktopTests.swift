import CommonCrypto
import XCTest
@testable import QuotaBarCore

/// Encrypts the way Electron's safeStorage does, with a synthetic password.
private func seal(_ plain: Data, password: String) -> String {
    let salt = Array("saltysalt".utf8)
    var key = [UInt8](repeating: 0, count: kCCKeySizeAES128)
    CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), password, password.utf8.count, salt, salt.count,
                         CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1), 1003, &key, key.count)
    let iv = [UInt8](repeating: 0x20, count: kCCBlockSizeAES128)
    var out = [UInt8](repeating: 0, count: plain.count + kCCBlockSizeAES128)
    var length = 0
    _ = plain.withUnsafeBytes {
        CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                key, key.count, iv, $0.baseAddress, plain.count, &out, out.count, &length)
    }
    return (Data("v10".utf8) + Data(out.prefix(length))).base64EncodedString()
}

final class ClaudeDesktopCredentialTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let later = 1_900_000_000_000.0
    private func key(_ account: String, scopes: String = "user:inference user:profile", host: String = "https://api.anthropic.com") -> String {
        "acct:\(account)|client:org:\(host):\(scopes)"
    }

    func testDecryptRoundTripAndWrongPassword() throws {
        let sealed = seal(Data(#"{"a":1}"#.utf8), password: "synthetic")
        XCTAssertEqual(try SafeStorage.decrypt(sealed, password: Data("synthetic".utf8)), Data(#"{"a":1}"#.utf8))
        let wrong = try? SafeStorage.decrypt(sealed, password: Data("other".utf8))
        XCTAssertNotEqual(wrong, Data(#"{"a":1}"#.utf8))
        XCTAssertThrowsError(try SafeStorage.decrypt("bm90IHYxMA==", password: Data("synthetic".utf8)))
    }
    func testPicksTheSignedInAccountsLatestProfileToken() throws {
        let entries: [String: Any] = [
            key("mine"): ["token": "current", "expiresAt": later, "subscriptionType": "max", "rateLimitTier": "default_claude_max_20x"],
            key("mine", scopes: "user:profile"): ["token": "older", "expiresAt": later - 1000],
            key("other"): ["token": "not-mine", "expiresAt": later + 1000],
            key("mine", scopes: "user:inference"): ["token": "no-profile-scope", "expiresAt": later + 2000],
            key("mine", host: "https://example.test"): ["token": "other-host", "expiresAt": later + 3000]
        ]
        let result = try CredentialParser.claudeDesktop(entries, accountID: "MINE", now: now)
        XCTAssertEqual(result.token, "current")
        XCTAssertEqual(result.planLabel, "Max (20x)")
        XCTAssertEqual(result.identity, "MINE")
    }
    func testExpiredAndSignedOutProfiles() {
        XCTAssertThrowsError(try CredentialParser.claudeDesktop([key("a"): ["token": "t", "expiresAt": 0]], accountID: "a", now: now)) {
            guard case ProviderError.expired = $0 else { return XCTFail("Wrong error") }
        }
        XCTAssertThrowsError(try CredentialParser.claudeDesktop([:], accountID: "a", now: now)) {
            guard case ProviderError.disconnected = $0 else { return XCTFail("Wrong error") }
        }
    }
    func testConfigKeepsNewerCacheLast() throws {
        let json = Data(#"{"lastKnownAccountUuid":"a","oauth:tokenCacheV2":"new","oauth:tokenCache":"old"}"#.utf8)
        XCTAssertEqual(try CredentialParser.claudeDesktopConfig(json).caches, ["old", "new"])
        XCTAssertThrowsError(try CredentialParser.claudeDesktopConfig(Data("{}".utf8)))
    }
}

final class AccountsFileTests: XCTestCase {
    private func snapshot(_ json: String) throws -> UsageSnapshot {
        try UsageParser.parse(.claudeDesktop1, data: Data(json.utf8), fetchedAt: Date(timeIntervalSince1970: 1_798_816_800))
    }
    private let full = #"{"seven_day":{"utilization":41.6,"resets_at":"2027-01-05T17:59:59.800000+00:00"},"limits":[{"kind":"weekly_all","percent":41},{"kind":"weekly_scoped","percent":68,"scope":{"model":{"display_name":"Fable"}}}]}"#

    func testScopedModelLimitIsParsed() throws {
        let result = try snapshot(full)
        XCTAssertEqual(result.provider, .claudeDesktop1)
        XCTAssertEqual(result.windows.map(\.title), ["Weekly · all models", "Fable weekly"])
        XCTAssertEqual(result.windows.last?.usedPercent, 68)
    }
    func testKeepsOtherWritersLinesAndReplacesOwn() throws {
        let existing = "account\tweek_used\tfable_week_used\tresets_utc\tread_utc\twritten_by\n"
            + "One\t99%\t68%\tr\tt\tSomeone else\n"
            + "One\t1%\t1%\tr\tt\tQuotaBar\n"
            + "Removed\t1%\t1%\tr\tt\tQuotaBar\n"
        let merged = AccountsFile.merge(existing, [.init(account: "One", snapshot: try snapshot(full))])
        XCTAssertEqual(merged.split(separator: "\n").map(String.init), [
            AccountsFile.header,
            "One\t99%\t68%\tr\tt\tSomeone else",
            "One\t42%\t68%\t2027-01-05T18:00Z\t2027-01-01T15:20Z\tQuotaBar"
        ])
    }
    func testUnreadAccountKeepsItsLastLineOrSaysUnknown() {
        let merged = AccountsFile.merge("One\t5%\t6%\tr\tt\tQuotaBar\n",
                                        [.init(account: "One", snapshot: nil), .init(account: "Two\tX", snapshot: nil)])
        XCTAssertEqual(merged.split(separator: "\n").dropFirst().map(String.init), [
            "One\t5%\t6%\tr\tt\tQuotaBar",
            "Two X\tunknown\tunknown\tunknown\tnever\tQuotaBar"
        ])
    }
    func testMissingModelLimitIsUnknownNotZero() throws {
        let merged = AccountsFile.merge("", [.init(account: "One", snapshot: try snapshot(#"{"seven_day":{"utilization":3}}"#))])
        XCTAssertTrue(merged.contains("One\t3%\tunknown\tunknown\t"))
    }
    func testFreshOnlyWhenEveryAccountWasJustRead() {
        let file = "One\t1%\t1%\tr\t2027-01-01T15:20Z\tQuotaBar\nTwo\t1%\t1%\tr\t2027-01-01T15:20Z\tSomeone else\n"
        let now = Date(timeIntervalSince1970: 1_798_816_920)
        XCTAssertTrue(AccountsFile.isFresh(file, accounts: ["One"], now: now, maxAge: 300))
        XCTAssertFalse(AccountsFile.isFresh(file, accounts: ["One"], now: now.addingTimeInterval(600), maxAge: 300))
        XCTAssertFalse(AccountsFile.isFresh(file, accounts: ["One", "Two"], now: now, maxAge: 300))
        XCTAssertFalse(AccountsFile.isFresh(file, accounts: [], now: now, maxAge: 300))
    }
    func testWriteCreatesFolderAndLeavesUnreadableFileAlone() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("nested/accounts.tsv")
        try AccountsFile.write([.init(account: "One", snapshot: nil)], to: url)
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).contains("One\t"))
        let binary = Data([0xff, 0xfe, 0xfd])
        try binary.write(to: url)
        XCTAssertThrowsError(try AccountsFile.write([.init(account: "One", snapshot: nil)], to: url))
        XCTAssertEqual(try Data(contentsOf: url), binary)
    }
}
