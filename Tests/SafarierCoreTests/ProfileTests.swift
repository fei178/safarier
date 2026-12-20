import XCTest
@testable import SafarierCore

final class ProfileTests: XCTestCase {
    func testAccountTOTPReadsStoredAuthenticatorURIWithoutChangingItsParameters() throws {
        let uri = "otpauth://totp/Example?secret=GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ"
        let code = try XCTUnwrap(AccountTOTP(storedKey: uri + "&digits=6&period=30&algorithm=SHA1"))
        let instant = Date(timeIntervalSince1970: 59)
        XCTAssertEqual(code.value(at: instant).code, "287082")
        XCTAssertEqual(AccountTOTP(storedKey: "gezd gnbv gy3t qojq gezd gnbv gy3t qojq")?.value(at: instant).code, "287082")
        for extra in ["&digits=8", "&period=60", "&algorithm=other", "&secret=abcd"] {
            XCTAssertNil(AccountTOTP(storedKey: uri + extra))
        }
        XCTAssertNil(AccountTOTP(storedKey: uri.replacingOccurrences(of: "/totp/", with: "/hotp/")))
    }

    func testAccountTOTPUsesRFC6238TimeStepsAndKeepsLeadingZeros() throws {
        // RFC 6238 附录 B 的公开测试向量，取六位显示，允许分组空格、小写和可选填充。
        let otp = try XCTUnwrap(AccountTOTP(base32: "gezd gnbv gy3t qojq GEZD GNBV GY3T QOJQ"))
        let last = otp.value(at: Date(timeIntervalSince1970: 59.9))
        XCTAssertEqual(last.code, "287082")
        XCTAssertEqual(last.remaining, 1)
        let next = otp.value(at: Date(timeIntervalSince1970: 60))
        XCTAssertEqual(next.code, "359152")
        XCTAssertEqual(next.remaining, 30)
        XCTAssertEqual(otp.value(at: Date(timeIntervalSince1970: 1111111109)).code, "081804")
        XCTAssertNotNil(AccountTOTP(base32: "MZXW6==="))
        for invalid in ["", " ", "0A11", "AB", "A", "MZ=XW6", "MZXW6="] { XCTAssertNil(AccountTOTP(base32: invalid)) }
    }

    func testValidProfilePasses() throws {
        let profile = Profile(
            name: "Work",
            mode: .persistent,
            languages: ["en-US", "en"],
            timeZoneIdentifier: "America/Los_Angeles",
            startURL: URL(string: "https://example.com"),
            notes: "note"
        )
        XCTAssertNoThrow(try profile.validate())
    }

    func testEmptyNameThrows() {
        let profile = Profile(name: "   ", mode: .ephemeral)
        XCTAssertThrowsError(try profile.validate()) { error in
            XCTAssertEqual(error as? ProfileValidationError, .emptyName)
        }
    }

    func testNameTooLongThrows() {
        let name = String(repeating: "a", count: 65)
        let profile = Profile(name: name, mode: .ephemeral)
        XCTAssertThrowsError(try profile.validate()) { error in
            XCTAssertEqual(error as? ProfileValidationError, .nameTooLong(65))
        }
    }

    func testInvalidLanguageTagThrows() {
        let profile = Profile(name: "P", mode: .ephemeral, languages: ["en_US"])
        XCTAssertThrowsError(try profile.validate()) { error in
            XCTAssertEqual(error as? ProfileValidationError, .invalidLanguageTag("en_US"))
        }
    }

    func testUnknownTimeZoneThrows() {
        let profile = Profile(name: "P", mode: .ephemeral, timeZoneIdentifier: "Mars/Phobos")
        XCTAssertThrowsError(try profile.validate()) { error in
            XCTAssertEqual(error as? ProfileValidationError, .unknownTimeZone("Mars/Phobos"))
        }
    }

    func testUnsupportedStartURLSchemeThrows() {
        let profile = Profile(name: "P", mode: .ephemeral, startURL: URL(string: "ftp://example.com"))
        XCTAssertThrowsError(try profile.validate()) { error in
            XCTAssertEqual(error as? ProfileValidationError, .unsupportedStartURLScheme("ftp"))
        }
    }

    func testLegacyJSONDecodesWithDefaults() throws {
        let json = """
        {
            "id": "11111111-2222-3333-4444-555555555555",
            "name": "Legacy",
            "mode": "persistent",
            "createdAt": 0
        }
        """
        let profile = try JSONDecoder().decode(Profile.self, from: Data(json.utf8))
        XCTAssertEqual(profile.name, "Legacy")
        XCTAssertTrue(profile.hideApplePayCardStatus)
        XCTAssertEqual(profile.mode, .persistent)
        XCTAssertNil(profile.proxyID)
        XCTAssertEqual(profile.languages, [])
        XCTAssertNil(profile.timeZoneIdentifier)
        XCTAssertNil(profile.startURL)
        XCTAssertEqual(profile.notes, "")
        XCTAssertEqual(profile.spi, [], "旧记录没有 spi 字段时保持关闭，不因默认值变化而改变已有环境")
        XCTAssertFalse(profile.followProxyLanguages)
        XCTAssertFalse(profile.followProxyTimeZone)
        XCTAssertFalse(profile.bypassSystemProxy)
    }

    func testAccountPasswordRoundTripsPlaintextAndLegacyReferenceStillDecodes() throws {
        let account = ProfilePlatformAccount(platform: "example.org", username: "sample", password: "fixture-password")
        let encoded = try JSONEncoder().encode(account)
        let decoded = try JSONDecoder().decode(ProfilePlatformAccount.self, from: encoded)
        XCTAssertEqual(decoded, account)
        XCTAssertTrue(String(decoding: encoded, as: UTF8.self).contains("fixture-password"))

        let legacy = """
        {"id":"11111111-2222-3333-4444-555555555555","platform":"example.org","username":"sample","passwordReference":"aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee","twoFactorReference":null}
        """
        let old = try JSONDecoder().decode(ProfilePlatformAccount.self, from: Data(legacy.utf8))
        XCTAssertNil(old.password)
        XCTAssertEqual(old.passwordReference, UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"))
    }

    func testApplePayCardStatusSettingRoundTripsAndClones() throws {
        XCTAssertTrue(Profile(name: "Default", mode: .persistent).hideApplePayCardStatus)
        let profile = Profile(name: "Opt out", mode: .persistent, hideApplePayCardStatus: false)
        let decoded = try JSONDecoder().decode(Profile.self, from: JSONEncoder().encode(profile))
        XCTAssertFalse(decoded.hideApplePayCardStatus)
        XCTAssertFalse(decoded.duplicated(name: "Copy").hideApplePayCardStatus)
    }

    func testFollowProxyFieldsRoundTrip() throws {
        let profile = Profile(name: "Follow", mode: .persistent, followProxyLanguages: true, followProxyTimeZone: true)
        let data = try JSONEncoder().encode(profile)
        let decoded = try JSONDecoder().decode(Profile.self, from: data)
        XCTAssertTrue(decoded.followProxyLanguages)
        XCTAssertTrue(decoded.followProxyTimeZone)
        XCTAssertEqual(decoded, profile)
        XCTAssertNoThrow(try decoded.validate())
    }

    func testPrivateProxyRoundTripsAndDuplicates() throws {
        let proxy = ProfileProxy(kind: .httpConnect, host: "proxy.example.com", port: 8080, username: "user")
        let profile = Profile(name: "Private", mode: .persistent, privateProxy: proxy)
        XCTAssertEqual(profile.outbound, .privateProxy(proxy))
        XCTAssertTrue(profile.hasOutboundProxy)
        XCTAssertFalse(profile.requiresSingbox(hasUpstreamProxy: { _ in false }))
        XCTAssertNoThrow(try profile.validate())

        let data = try JSONEncoder().encode(profile)
        XCTAssertEqual(try JSONDecoder().decode(Profile.self, from: data), profile)
        let copy = profile.duplicated(name: "Private Copy")
        XCTAssertNotEqual(copy.id, profile.id)
        XCTAssertEqual(copy.privateProxy, proxy)
        XCTAssertEqual(ProfileProxy.credentialKey(for: copy.id), "profile-proxy.\(copy.id.uuidString)")
    }

    func testDuplicateNameAddsIncrementingSuffix() {
        XCTAssertEqual(Profile.duplicateName(for: "美国-工作", existing: []), "美国-工作 副本")
        XCTAssertEqual(Profile.duplicateName(for: "美国-工作", existing: ["美国-工作", "美国-工作 副本"]), "美国-工作 副本 2")
        XCTAssertEqual(
            Profile.duplicateName(for: "美国-工作", existing: ["美国-工作 副本", "美国-工作 副本 2", "美国-工作 副本 3"]),
            "美国-工作 副本 4"
        )
        XCTAssertEqual(Profile.duplicateName(for: "  A  ", existing: []), "A 副本")
    }

    func testDuplicateNameStaysWithinMaxLength() throws {
        let long = String(repeating: "长", count: 64)
        let first = Profile.duplicateName(for: long, existing: [])
        XCTAssertEqual(first.count, Profile.maxNameLength)
        XCTAssertTrue(first.hasSuffix(" 副本"))
        let second = Profile.duplicateName(for: long, existing: [first])
        XCTAssertEqual(second.count, Profile.maxNameLength)
        XCTAssertTrue(second.hasSuffix(" 副本 2"))
        XCTAssertNoThrow(try Profile(name: second, mode: .persistent).validate())
    }

    func testDuplicatedCopiesSettingsWithNewID() {
        let original = Profile(
            name: "原环境", mode: .ephemeral, proxyID: UUID(),
            createdAt: Date(timeIntervalSince1970: 100),
            languages: ["th-TH", "th"], timeZoneIdentifier: "Asia/Bangkok",
            followProxyLanguages: true, followProxyTimeZone: false,
            startURL: URL(string: "https://example.com"), notes: "备注",
            spi: [.fingerprintingProtections, .disableWebRTC],
            subscriptionID: UUID(), nodeName: "🇹🇭 Bangkok 01", deviceModel: "macbook-air-13-m2"
        )
        let copy = original.duplicated(name: "原环境 副本")
        XCTAssertNotEqual(copy.id, original.id)
        XCTAssertEqual(copy.name, "原环境 副本")
        XCTAssertGreaterThan(copy.createdAt, original.createdAt)
        XCTAssertEqual(copy.mode, original.mode)
        XCTAssertEqual(copy.proxyID, original.proxyID)
        XCTAssertEqual(copy.languages, original.languages)
        XCTAssertEqual(copy.timeZoneIdentifier, original.timeZoneIdentifier)
        XCTAssertEqual(copy.followProxyLanguages, original.followProxyLanguages)
        XCTAssertEqual(copy.followProxyTimeZone, original.followProxyTimeZone)
        XCTAssertEqual(copy.startURL, original.startURL)
        XCTAssertEqual(copy.notes, original.notes)
        XCTAssertEqual(copy.spi, original.spi)
        XCTAssertEqual(copy.subscriptionID, original.subscriptionID)
        XCTAssertEqual(copy.nodeName, original.nodeName)
        XCTAssertEqual(copy.deviceModel, original.deviceModel)
    }

    func testEncodeDecodeRoundTrip() throws {
        let profile = Profile(
            name: "RoundTrip",
            mode: .ephemeral,
            proxyID: UUID(),
            languages: ["ja-JP"],
            timeZoneIdentifier: "Asia/Tokyo",
            startURL: URL(string: "https://example.org/start"),
            notes: "hello"
        )
        let data = try JSONEncoder().encode(profile)
        let decoded = try JSONDecoder().decode(Profile.self, from: data)
        XCTAssertEqual(decoded, profile)
    }

    func testBypassSystemProxyRoundTripsClonesAndRejectsConflictingOutbound() throws {
        let localDirect = Profile(name: "LocalDirect", mode: .persistent, bypassSystemProxy: true)
        XCTAssertNoThrow(try localDirect.validate())
        XCTAssertFalse(localDirect.hasOutboundProxy, "本机网络直连不视作远程代理")
        XCTAssertFalse(localDirect.spi.contains(.disableWebRTC), "直连默认不强制关闭 WebRTC")

        let decoded = try JSONDecoder().decode(Profile.self, from: JSONEncoder().encode(localDirect))
        XCTAssertTrue(decoded.bypassSystemProxy)
        XCTAssertTrue(decoded.duplicated(name: "LocalDirect 副本").bypassSystemProxy)

        let conflicts: [Profile] = [
            Profile(name: "WithProxy", mode: .persistent, proxyID: UUID(), bypassSystemProxy: true),
            Profile(name: "WithSub", mode: .persistent, subscriptionID: UUID(), nodeName: "node", bypassSystemProxy: true),
            Profile(name: "WithCustom", mode: .persistent, customOutboundJSON: "{\"type\":\"socks\"}", bypassSystemProxy: true),
        ]
        for conflict in conflicts {
            XCTAssertThrowsError(try conflict.validate()) { error in
                XCTAssertEqual(error as? ProfileValidationError, .conflictingOutbound)
            }
        }
    }

    func testOutboundAtomicSwitchingClearsMutuallyExclusiveFieldsAndReportsSingboxRequirement() throws {
        var profile = Profile(name: "Switch", mode: .persistent)
        XCTAssertEqual(profile.outbound, .direct(bypassSystemProxy: false))
        XCTAssertFalse(profile.requiresSingbox(hasUpstreamProxy: { _ in false }))

        profile.setOutbound(.direct(bypassSystemProxy: true))
        XCTAssertEqual(profile.outbound, .direct(bypassSystemProxy: true))
        XCTAssertTrue(profile.requiresSingbox(hasUpstreamProxy: { _ in false }))
        XCTAssertNoThrow(try profile.validate())

        let proxyID = UUID()
        profile.setOutbound(.proxy(proxyID))
        XCTAssertEqual(profile.outbound, .proxy(proxyID))
        XCTAssertFalse(profile.bypassSystemProxy)
        XCTAssertFalse(profile.requiresSingbox(hasUpstreamProxy: { _ in false }))
        XCTAssertTrue(profile.requiresSingbox(hasUpstreamProxy: { $0 == proxyID }))
        XCTAssertNoThrow(try profile.validate())

        let subID = UUID()
        profile.setOutbound(.subscriptionNode(subscriptionID: subID, nodeName: "node-1"))
        XCTAssertEqual(profile.outbound, .subscriptionNode(subscriptionID: subID, nodeName: "node-1"))
        XCTAssertNil(profile.proxyID)
        XCTAssertTrue(profile.requiresSingbox(hasUpstreamProxy: { _ in false }))
        XCTAssertNoThrow(try profile.validate())

        profile.setOutbound(.customSingbox("{\"type\":\"socks\"}"))
        XCTAssertEqual(profile.outbound, .customSingbox("{\"type\":\"socks\"}"))
        XCTAssertNil(profile.subscriptionID)
        XCTAssertNil(profile.nodeName)
        XCTAssertTrue(profile.requiresSingbox(hasUpstreamProxy: { _ in false }))
        XCTAssertNoThrow(try profile.validate())
    }
}
