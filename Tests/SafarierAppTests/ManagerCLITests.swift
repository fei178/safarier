import XCTest
import SafarierCore
import SafarierWebKit
@testable import Safarier

/// 命令行 `--lang` / `--tz` 的来源选项和自定义值。
@MainActor
final class ManagerCLITests: XCTestCase {
    func testDeviceCheckAcceptsOnlyAnOptionalPreset() throws {
        XCTAssertNil(try ManagerCLI.checkModel([]))
        for model in MacDeviceModel.presets {
            XCTAssertEqual(try ManagerCLI.checkModel([model.id]), model)
        }
        for args in [["none"], ["unknown"], ["--url", "about:blank"], ["--proxy", "test"], ["--profile", "test"],
                     [MacDeviceModel.macBookAir13M2.id, "--spi", "none"], [UUID().uuidString]] {
            XCTAssertEqual(ManagerCLI.run(["device", "check"] + args), 64)
        }
        XCTAssertTrue(ManagerCLI.usage.contains("safarier device check [MODEL]"))
    }

    func testDeviceCalibrationRequiresReviewedSafariAndExactConditions() throws {
        let model = MacDeviceModel.macBookAir13M2
        let viewport = CGSize(width: 1000, height: 650)
        let window = DeviceCheck.WindowMeasurement(frame: CGRect(x: 0, y: 0, width: 1000, height: 702), viewport: viewport,
                                                    toolbarVisible: true, fullScreen: false, inWorkspace: true)
        let page = ["viewport": [1000, 650]]
        // 仅验证匹配规则的临时夹具，不随项目发布为真机数据。
        let sample: [String: Any] = [
            "reviewed": true, "source": "targetSafari", "webKitEvidence": "safariProcess", "model": model.id,
            "macOS": "26.2.0", "macOSBuild": "test-build", "safariVersion": "26.2", "webKitBuild": "21623.1.11.2",
            "display": "builtIn", "logicalSize": [model.screenWidth, model.screenHeight], "workspace": [model.availWidth, model.availHeight],
            "mode": "ephemeral", "toolbarVisible": true, "fullScreen": false, "advancedPrivacy": true, "viewport": page["viewport"]!,
            "dpr": model.scale, "p3": true, "screen": [model.screenWidth, model.screenHeight], "colorDepth": 24,
        ]
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        func reference(_ overrides: [String: Any] = [:], loaded: String? = "21623.1.11.2", privacy: Bool? = true) throws
            -> (status: [String: String], samples: [SafariDisplaySample]) {
            let data = try JSONSerialization.data(withJSONObject: [sample.merging(overrides) { _, new in new }])
            try data.write(to: file)
            let baseline = SafarierWebKitInfo.engineBaseline(loadedWebKit: loaded, installedSafari: "26.2", safariStagedWebKit: "21623.1.11.2")
            let result = DeviceCheck.reference(model: model, baseline: baseline, macOS: "26.2.0", build: "test-build",
                                               window: window, privacy: privacy, page: page, path: file.path)
            XCTAssertEqual(try Data(contentsOf: file), data)
            return result
        }
        let exact = try reference()
        XCTAssertEqual(exact.status["status"], "matchingSample")
        XCTAssertEqual(exact.samples.count, 1)
        for (key, value) in ["source": "specification", "reviewed": false, "webKitEvidence": "stagedFramework",
                             "model": MacDeviceModel.macStudioM2Ultra.id, "mode": "persistent", "advancedPrivacy": false,
                             "fullScreen": true, "toolbarVisible": false, "display": "external", "logicalSize": [1000, 800],
                             "workspace": [1000, 750], "viewport": [800, 600], "macOS": "26.2.1"] as [String: Any] {
            XCTAssertTrue(try reference([key: value]).samples.isEmpty, key)
        }
        XCTAssertEqual(try reference(["macOSBuild": "new-build"]).status["reason"], "systemBuildMismatch")
        XCTAssertEqual(try reference(loaded: "21623.1.11.3").status["reason"], "webKitBuildMismatch")
        XCTAssertEqual(try reference(loaded: nil).status["reason"], "missingBuildEvidence")
        XCTAssertEqual(try reference(privacy: nil).status["reason"], "unverifiedConditions")
        XCTAssertEqual(try reference(["dpr": "invalid"]).status["reason"], "invalidSampleFile")

        let observed: [String: Any] = ["screen": [model.screenWidth, model.screenHeight], "dpr": Double(model.scale),
                                       "p3": false, "hdr": false, "colorDepth": 24, "pixelDepth": 24]
        let checks = ["screen": "privacyWindowSize", "dpr": "match", "p3": "different", "hdr": "match", "colorDepth": "internallyConsistent"]
        let safari = DeviceCheck.compareSafari(exact.samples, page: observed, checks: checks)
        XCTAssertEqual(safari, ["dpr": "match", "p3": "different", "colorDepth": "match"])
        let converged = try reference(["outer": observed["screen"]!])
        let geometry = DeviceCheck.compareSafari(converged.samples, page: observed, checks: ["screen": "match"])
        XCTAssertEqual(geometry["screen"], "unverifiedUnderPrivacy")
        let conflict = try reference(["dpr": 1])
        let combined = DeviceCheck.compareSafari(conflict.samples + exact.samples, page: observed, checks: checks)
        XCTAssertEqual(combined["dpr"], "conflictingSamples")
        let native = ["screen": ["status": "installedOnly"], "p3": ["status": "readbackMatch"]]
        let levels = DeviceCheck.levels(specification: sample, native: native, checks: checks, safari: safari)
        XCTAssertEqual(levels["screen"], "specification")
        XCTAssertEqual(levels["p3"], "nativeVerified")
        XCTAssertEqual(levels["dpr"], "safariVerified")
        XCTAssertEqual(levels["hdr"], "pageVerified")
        XCTAssertEqual(levels["colorDepth"], "safariVerified")
        XCTAssertNil(levels["pixelDepth"])
    }

    func testDeviceGeometryDistinguishesReadbackFromPrivacyConvergence() {
        let target = ["screen": [1680, 1050], "available": [1680, 1025]]
        let frame = CGSize(width: 900, height: 700)
        func check(_ screen: [Int], privacy: Bool?) -> String? {
            DeviceCheck.checks(page: ["screen": screen], expected: target, frame: frame, viewport: frame, privacy: privacy)["screen"]
        }
        XCTAssertEqual(check([1680, 1050], privacy: true), "match")
        XCTAssertEqual(check([900, 700], privacy: true), "privacyWindowSize")
        XCTAssertEqual(check([1000, 600], privacy: true), "unverifiedUnderPrivacy")
        XCTAssertEqual(check([1680, 1050], privacy: nil), "privacyUnknown")
        XCTAssertEqual(check([1000, 600], privacy: false), "different")
    }

    func testLanguageOption() {
        for raw in ["proxy", "auto", "PROXY"] {
            let option = ManagerCLI.parseLanguageOption(raw)
            XCTAssertTrue(option.follow, raw)
            XCTAssertEqual(option.languages, [], raw)
        }
        for raw in ["timezone", "TIMEZONE", "system", "none"] {
            let option = ManagerCLI.parseLanguageOption(raw)
            XCTAssertFalse(option.follow, raw)
            XCTAssertEqual(option.languages, [], raw)
        }
        let custom = ManagerCLI.parseLanguageOption("th-TH, th")
        XCTAssertFalse(custom.follow)
        XCTAssertEqual(custom.languages, ["th-TH", "th"])
    }

    func testTimeZoneOption() {
        for raw in ["proxy", "auto"] {
            let option = ManagerCLI.parseTimeZoneOption(raw)
            XCTAssertTrue(option.follow, raw)
            XCTAssertNil(option.identifier, raw)
        }
        for raw in ["system", "none"] {
            let option = ManagerCLI.parseTimeZoneOption(raw)
            XCTAssertFalse(option.follow, raw)
            XCTAssertNil(option.identifier, raw)
        }
        let custom = ManagerCLI.parseTimeZoneOption("Asia/Bangkok")
        XCTAssertFalse(custom.follow)
        XCTAssertEqual(custom.identifier, "Asia/Bangkok")
    }

    func testExtensionImportRejectsProfileOptionBeforeInstalling() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let previous = ProcessInfo.processInfo.environment["SAFARIER_HOME"]
        setenv("SAFARIER_HOME", root.path, 1)
        defer { if let previous { setenv("SAFARIER_HOME", previous, 1) } else { unsetenv("SAFARIER_HOME") } }
        let workspace = SafarierWorkspace(root: root)
        let source = root.appendingPathComponent("Example")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Example","version":"1"}"#.utf8).write(to: source.appendingPathComponent("manifest.json"))
        XCTAssertEqual(ManagerCLI.run(["ext", "add", source.path, "--profile", UUID().uuidString]), 64)
        XCTAssertTrue(try workspace.extensionRecords().isEmpty)
        XCTAssertEqual(ManagerCLI.run(["ext", "add", source.path]), 0)
        let record = try XCTUnwrap(workspace.extensionRecords().first)
        XCTAssertFalse(record.isEnabled)
        XCTAssertEqual(ManagerCLI.run(["ext", "list"]), 0)
        XCTAssertEqual(ManagerCLI.run(["ext", "remove", record.name]), 0)
        XCTAssertTrue(try workspace.extensionRecords().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.extensionResourceURL(for: record).path))
    }

    func testCLIUpdatesAndClearsUpstreamAndProtectsReferences() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let previous = ProcessInfo.processInfo.environment["SAFARIER_HOME"]
        setenv("SAFARIER_HOME", root.path, 1)
        defer { if let previous { setenv("SAFARIER_HOME", previous, 1) } else { unsetenv("SAFARIER_HOME") } }
        let workspace = SafarierWorkspace(root: root)
        let entry = ProxySettings(name: "Entry", kind: .socks5, host: "192.0.2.1", port: 1080)
        let exit = ProxySettings(name: "Exit", kind: .httpConnect, host: "192.0.2.2", port: 8080)
        try workspace.proxies.insert(entry)
        try workspace.proxies.insert(exit)
        XCTAssertEqual(ManagerCLI.run(["proxy", "update", exit.id.uuidString, "--upstream-proxy", entry.id.uuidString]), 0)
        XCTAssertEqual(try workspace.proxies.record(id: exit.id)?.upstream, .proxy(entry.id))
        XCTAssertNotEqual(ManagerCLI.run(["proxy", "delete", entry.id.uuidString]), 0)
        XCTAssertNotEqual(ManagerCLI.run(["proxy", "update", entry.id.uuidString, "--upstream-proxy", exit.id.uuidString]), 0)
        XCTAssertNotEqual(ManagerCLI.run(["proxy", "update", exit.id.uuidString, "--upstream-proxy", exit.id.uuidString]), 0)
        XCTAssertEqual(ManagerCLI.run(["proxy", "update", exit.id.uuidString, "--upstream-proxy", "none"]), 0)
        XCTAssertNil(try workspace.proxies.record(id: exit.id)?.upstream)
        XCTAssertEqual(ManagerCLI.run(["proxy", "add", "--name", "Chained", "--kind", "socks5", "--host", "192.0.2.3", "--port", "1080", "--upstream-proxy", entry.id.uuidString]), 0)
        XCTAssertEqual(try workspace.proxies.all().last?.upstream, .proxy(entry.id))
    }

    func testCLIProfileCreateUpdateAndConflictsForBypassSystemProxy() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let previous = ProcessInfo.processInfo.environment["SAFARIER_HOME"]
        setenv("SAFARIER_HOME", root.path, 1)
        defer { if let previous { setenv("SAFARIER_HOME", previous, 1) } else { unsetenv("SAFARIER_HOME") } }
        let workspace = SafarierWorkspace(root: root)
        let proxy = ProxySettings(name: "P", kind: .socks5, host: "192.0.2.10", port: 1080)
        try workspace.proxies.insert(proxy)

        XCTAssertEqual(ManagerCLI.run(["profile", "create", "--name", "LocalOnly", "--bypass-system-proxy"]), 0)
        let created = try XCTUnwrap(workspace.profiles.all().first { $0.name == "LocalOnly" })
        XCTAssertTrue(created.bypassSystemProxy)
        XCTAssertFalse(created.hasOutboundProxy)
        XCTAssertEqual(ManagerCLI.run(["profile", "list"]), 0)

        XCTAssertNotEqual(ManagerCLI.run(["profile", "create", "--name", "Conflict", "--bypass-system-proxy", "--proxy", proxy.id.uuidString]), 0)
        XCTAssertNotEqual(ManagerCLI.run(["profile", "update", created.id.uuidString, "--bypass-system-proxy", "--no-bypass-system-proxy"]), 0)

        XCTAssertEqual(ManagerCLI.run(["profile", "update", created.id.uuidString, "--no-bypass-system-proxy"]), 0)
        XCTAssertEqual(try workspace.profiles.record(id: created.id)?.bypassSystemProxy, false)

        XCTAssertEqual(ManagerCLI.run(["profile", "update", created.id.uuidString, "--proxy", proxy.id.uuidString]), 0)
        XCTAssertNotEqual(ManagerCLI.run(["profile", "update", created.id.uuidString, "--bypass-system-proxy"]), 0, "未显式解绑代理时应拒绝直接开启本机直连")
        XCTAssertNotEqual(ManagerCLI.run(["profile", "update", created.id.uuidString, "--node", "none", "--bypass-system-proxy"]), 0, "仅传 --node none 时仍保留独立代理，必须拒绝开启本机直连")
        XCTAssertEqual(try workspace.profiles.record(id: created.id)?.proxyID, proxy.id, "失败后原独立代理必须保持完整不被清空")
        XCTAssertEqual(ManagerCLI.run(["profile", "update", created.id.uuidString, "--proxy", "none", "--bypass-system-proxy"]), 0)
        let updated = try XCTUnwrap(workspace.profiles.record(id: created.id))
        XCTAssertNil(updated.proxyID)
        XCTAssertTrue(updated.bypassSystemProxy)

        XCTAssertNotEqual(ManagerCLI.run(["profile", "create", "--name", "InvalidFollow", "--bypass-system-proxy", "--lang", "proxy"]), 0, "本机网络直连不允许跟随代理语言")
        XCTAssertNotEqual(ManagerCLI.run(["profile", "update", created.id.uuidString, "--tz", "proxy"]), 0, "直连/本机网络环境不允许更新为跟随代理时区")
    }

    func testPrivateCredentialsFollowCLICloneUnbindAndDelete() throws {
        try checkPrivateCredentials(revision: nil)
        try checkPrivateCredentials(revision: UUID())
    }

    private func checkPrivateCredentials(revision: UUID?) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SafarierWorkspace(root: root)
        let credentials = InMemoryCredentialStore()
        var proxy = ProfileProxy(kind: .httpConnect, host: "proxy.example", port: 8080, username: "user")
        proxy.passwordRevision = revision
        let profile = Profile(name: "Original", mode: .ephemeral, privateProxy: proxy)
        let key = proxy.credentialKey(for: profile.id)
        try workspace.profiles.insert(profile)
        try credentials.setPassword("test-password", forKey: key)
        try workspace.pendingCookieImports.stage(PendingCookieImport(raw: "a=b", targetDomain: "example.com"), for: profile.id)

        let source = try ParsedArguments([profile.id.uuidString])
        XCTAssertEqual(try ManagerCLI.cloneProfile(workspace, source, credentials: credentials), 0)
        let copy = try XCTUnwrap(workspace.profiles.all().first { $0.id != profile.id })
        let copyKey = try XCTUnwrap(copy.privateProxy?.credentialKey(for: copy.id))
        XCTAssertEqual(try credentials.password(forKey: copyKey), "test-password")
        XCTAssertNil(try workspace.pendingCookieImports.load(for: copy.id))

        let invalidUpdate = try ParsedArguments([copy.id.uuidString, "--proxy", "none", "--name", ""])
        XCTAssertThrowsError(try ManagerCLI.updateProfile(workspace, invalidUpdate, credentials: credentials))
        XCTAssertEqual(try credentials.password(forKey: copyKey), "test-password")
        let unbind = try ParsedArguments([copy.id.uuidString, "--proxy", "none"])
        XCTAssertEqual(try ManagerCLI.updateProfile(workspace, unbind, credentials: credentials), 0)
        XCTAssertNil(try credentials.password(forKey: copyKey))
        XCTAssertEqual(try credentials.password(forKey: key), "test-password")

        XCTAssertEqual(try ManagerCLI.deleteProfile(workspace, source, credentials: credentials), 0)
        XCTAssertNil(try credentials.password(forKey: key))
        XCTAssertNil(try workspace.pendingCookieImports.load(for: profile.id))
    }
}
