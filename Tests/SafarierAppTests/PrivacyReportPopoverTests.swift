import XCTest
import AppKit
import SafarierCore
@testable import Safarier

@MainActor
final class PrivacyReportPopoverTests: XCTestCase {
    func testSiteSubtitleUsesDomainOrStartPageFallback() {
        XCTAssertEqual(PrivacyReportPopover.siteSubtitle(for: nil), "当前环境隐私护盾已就绪")
        XCTAssertEqual(PrivacyReportPopover.siteSubtitle(for: URL(string: "about:blank")), "当前环境隐私护盾已就绪")
        XCTAssertEqual(PrivacyReportPopover.siteSubtitle(for: URL(string: "https://www.example.com/check")), "example.com")
        XCTAssertEqual(PrivacyReportPopover.siteSubtitle(for: URL(string: "https://browserleaks.com/canvas")), "browserleaks.com")
    }

    func testMakeViewControllerBuilds340ptPopoverWithExpectedSections() {
        let profile = Profile(
            name: "美区住宅环境",
            mode: .ephemeral,
            languages: ["en-US", "en"],
            timeZoneIdentifier: "America/Los_Angeles"
        )
        var report = PrivacyCapabilityReport()
        report.set(.active("AFP"), for: .advancedPrivacyProtections)
        report.set(.active("ephemeral"), for: .dataIsolation)
        report.set(.active("socks5"), for: .proxy)

        let controller = PrivacyReportPopover.makeViewController(
            profile: profile,
            currentURL: URL(string: "https://www.example.com/"),
            report: report,
            outboundDescription: "SOCKS5 127.0.0.1:1080"
        )

        XCTAssertEqual(controller.preferredContentSize.width, 340)
        XCTAssertGreaterThan(controller.preferredContentSize.height, 200)

        let labels = collectTexts(in: controller.view)
        XCTAssertTrue(labels.contains("隐私报告"))
        XCTAssertTrue(labels.contains("example.com"))
        XCTAssertTrue(labels.contains("当前环境：美区住宅环境"))
        XCTAssertTrue(labels.contains("起源浏览器原生防指纹保护"))
        XCTAssertTrue(labels.contains("独立网站数据沙盒"))
        XCTAssertTrue(labels.contains("出站代理通道"))
        XCTAssertTrue(labels.contains { $0.contains("系统字体白名单隔离") && $0.contains("区域时区引擎同步") })
        XCTAssertTrue(labels.contains { $0.contains("SOCKS5 127.0.0.1:1080") && $0.contains("Fail-Closed") })

        let buttons = collectButtons(in: controller.view)
        XCTAssertTrue(buttons.contains { $0.title == "拷贝环境诊断摘要" })
    }

    func testPrivacySwitchAloneDoesNotVerifyPageCapabilities() throws {
        let profile = Profile(name: "privacy", mode: .ephemeral, spi: .fingerprintingProtections)
        for state in [CapabilityState.notRequested, .unavailable("missing"), .degraded("failed"), .unverified("pending"), .active("readback")] {
            let report = PrivacyCapabilityReport(states: [.advancedPrivacyProtections: state])
            let item = try XCTUnwrap(PrivacyReportPopover.protectionItems(profile: profile, report: report, outboundDescription: "").first)
            XCTAssertEqual(item.isActive, state.name == "active")
            XCTAssertFalse(item.detail.contains("噪声已启用"))
        }
    }

    func testLocaleRowOnlyConfirmsReportedProtections() throws {
        let profile = Profile(name: "privacy", mode: .ephemeral, languages: ["en-US", "en"], timeZoneIdentifier: "America/Los_Angeles")
        let active = CapabilityState.active("readback")
        let confirmed = PrivacyCapabilityReport(states: [.fontAllowlist: active, .languages: active, .timeZone: active])
        let item = try localeItem(profile, confirmed)
        XCTAssertTrue(item.isActive)
        XCTAssertEqual(item.detail, "系统字体白名单隔离 · en-US, en · America/Los_Angeles")

        let cases: [(PrivacyFeature, CapabilityState, String)] = [
            (.fontAllowlist, .notRequested, "字体白名单：未请求 · en-US, en · America/Los_Angeles"),
            (.fontAllowlist, .degraded("failed"), "字体白名单：已降级 · en-US, en · America/Los_Angeles"),
            (.languages, .unavailable("mismatch"), "系统字体白名单隔离 · 语言：不可用 · America/Los_Angeles"),
            (.timeZone, .unverified("pending"), "系统字体白名单隔离 · en-US, en · 时区：未验证"),
        ]
        for (feature, state, detail) in cases {
            var report = confirmed
            report.set(state, for: feature)
            let row = try localeItem(profile, report)
            XCTAssertFalse(row.isActive, feature.rawValue)
            XCTAssertEqual(row.detail, detail)
        }

        let missing = try localeItem(profile, PrivacyCapabilityReport())
        XCTAssertFalse(missing.isActive)
        XCTAssertEqual(missing.detail, "字体白名单：未评估 · 语言：未评估 · 时区：未评估")
    }

    func testFollowingSystemDoesNotCountAsAnActiveOverride() throws {
        let active = CapabilityState.active("readback")
        let report = PrivacyCapabilityReport(states: [.fontAllowlist: active, .languages: active, .timeZone: active])
        let systemLanguage = try localeItem(Profile(name: "privacy", mode: .ephemeral, timeZoneIdentifier: "UTC"), report)
        XCTAssertFalse(systemLanguage.isActive)
        XCTAssertEqual(systemLanguage.detail, "系统字体白名单隔离 · 跟随系统语言 · UTC")
        let systemZone = try localeItem(Profile(name: "privacy", mode: .ephemeral, languages: ["en"]), report)
        XCTAssertFalse(systemZone.isActive)
        XCTAssertEqual(systemZone.detail, "系统字体白名单隔离 · en · 跟随系统时区")

        let defaults = PrivacyCapabilityReport(states: [.fontAllowlist: .notRequested, .languages: .notRequested, .timeZone: .notRequested])
        let row = try localeItem(Profile(name: "privacy", mode: .ephemeral), defaults)
        XCTAssertFalse(row.isActive)
        XCTAssertEqual(row.detail, "字体白名单：未请求 · 跟随系统语言 · 跟随系统时区")
    }

    private func localeItem(_ profile: Profile, _ report: PrivacyCapabilityReport) throws -> PrivacyReportPopover.ProtectionItem {
        let items = PrivacyReportPopover.protectionItems(profile: profile, report: report, outboundDescription: "")
        return try XCTUnwrap(items.first { $0.title == "系统字体白名单隔离 & 区域时区引擎同步" })
    }

    func testCopyDiagnosticsButtonDispatchesBrowserAction() {
        _ = NSApplication.shared
        let profile = Profile(name: "测试环境", mode: .persistent)
        let controller = PrivacyReportPopover.makeViewController(
            profile: profile,
            currentURL: nil,
            report: PrivacyCapabilityReport(),
            outboundDescription: "直连"
        )
        let button = collectButtons(in: controller.view).first { $0.title == "拷贝环境诊断摘要" }
        XCTAssertNotNil(button)
        XCTAssertNotNil(button?.target)
        XCTAssertNotNil(button?.action)
        if let action = button?.action, let target = button?.target as? NSObject {
            XCTAssertTrue(target.responds(to: action))
        }
    }

    func testLocalDirectOutboundShowsActiveFailClosedProtection() {
        let profile = Profile(name: "本地业务", mode: .persistent, bypassSystemProxy: true)
        let items = PrivacyReportPopover.protectionItems(
            profile: profile,
            report: PrivacyCapabilityReport(),
            outboundDescription: "本机网络（en0）"
        )
        let proxyItem = items.first { $0.title == "出站代理通道" }
        XCTAssertNotNil(proxyItem)
        XCTAssertTrue(proxyItem?.detail.contains("本机网络（en0）") == true)
        XCTAssertTrue(proxyItem?.detail.contains("Fail-Closed 零泄漏保护已启用") == true)
    }

    private func collectTexts(in view: NSView) -> [String] {
        var result: [String] = []
        if let field = view as? NSTextField {
            result.append(field.stringValue)
        }
        for subview in view.subviews {
            result.append(contentsOf: collectTexts(in: subview))
        }
        return result
    }

    private func collectButtons(in view: NSView) -> [NSButton] {
        var result: [NSButton] = []
        if let button = view as? NSButton {
            result.append(button)
        }
        for subview in view.subviews {
            result.append(contentsOf: collectButtons(in: subview))
        }
        return result
    }
}
