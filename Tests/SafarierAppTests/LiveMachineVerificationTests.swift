import XCTest
import AppKit
import WebKit
import SafarierCore
import SafarierWebKit
@testable import Safarier

/// 实体机常规检测：每次 `swift test` 都在这台机器的真实 WebKit 上跑一遍检测站常用的探测。
///
/// - 字体：在 WKWebView 的主线程和 Worker 里原样跑 fuck-claude.vercel.app 的 Canvas measureText 宽度探测
///   （27 款简繁中文字体及本地化名称、16 款国产厂商字体），用 Runner 同一套配置工厂；
/// - 时区、语言、屏幕：启动真实的 Runner 进程（`run --probe`，带 -AppleLanguages、TZ 和屏幕模拟），
///   读它在主线程和 Worker 里实际看到的值。语言和屏幕是进程级设置，只能这样端到端地测。
@MainActor
final class LiveMachineVerificationTests: XCTestCase {
    /// 检测站的简繁中文字体列表（FONTS_SC + FONTS_TC）。
    static let chineseFonts = [
        "Microsoft YaHei", "Microsoft YaHei UI", "SimSun", "NSimSun", "SimHei", "KaiTi", "FangSong", "DengXian", "PingFang SC",
        "Hiragino Sans GB", "STHeiti", "STSong", "Songti SC", "Source Han Sans CN", "Source Han Sans SC", "Noto Sans CJK SC",
        "Noto Serif CJK SC", "WenQuanYi Micro Hei", "WenQuanYi Zen Hei", "Microsoft JhengHei", "PMingLiU", "MingLiU", "DFKai-SB",
        "PingFang TC", "PingFang HK", "Source Han Sans TW", "Noto Sans CJK TC",
    ]
    /// 检测站的国产厂商 / 软件字体列表（FONTS_CN_VENDOR）。
    static let vendorFonts = [
        "MiSans", "MIUI", "HarmonyOS Sans SC", "HarmonyOS Sans", "HONOR Sans", "OPPO Sans", "vivo Sans", "Alibaba PuHuiTi",
        "Alibaba Sans", "DingTalk JinBuTi", "Douyin Sans", "HYQiHei", "FZShuSong-Z01S", "FZKai-Z03S", "FZHei-B01S", "FZFangSong-Z02S",
    ]
    static let assetAndUserFonts = ["PingFang SC", "PingFang TC", "PingFang HK", "苹方-简", "Microsoft YaHei"]
    static let baseCJKFonts = ["Hiragino Sans GB", "Songti SC", "STSong", "Heiti SC", "Heiti TC"]
    static let standardFonts = ["Times", "Courier", "Helvetica"]

    /// 检测站的 isFontAvailable 原样照搬：72px，monospace / sans-serif / serif 三个基准，宽度差超过 0.5 就算装了。
    /// Worker 里用 OffscreenCanvas 跑同一个函数。
    static let fontProbeScript = """
    const detect = (makeContext, chinese, vendor, standard) => {
      const ctx = makeContext();
      if (!ctx) return { error: 'canvas unavailable' };
      const isFontAvailable = (font) => {
        const testString = '中文字体检测ABCabc012';
        const size = '72px';
        const bases = ['monospace', 'sans-serif', 'serif'];
        return bases.some((base) => {
          ctx.font = `${size} ${base}`;
          const baseWidth = ctx.measureText(testString).width;
          ctx.font = `${size} "${font}", ${base}`;
          const testWidth = ctx.measureText(testString).width;
          return Math.abs(testWidth - baseWidth) > 0.5;
        });
      };
      return { chinese: chinese.filter(isFontAvailable), vendor: vendor.filter(isFontAvailable), standard: standard.filter(isFontAvailable) };
    };
    const main = detect(() => document.createElement('canvas').getContext('2d'), chinese, vendor, standard);
    const source = 'const detect = ' + detect.toString() + '; postMessage(detect(() => new OffscreenCanvas(16, 16).getContext("2d"), '
      + JSON.stringify(chinese) + ', ' + JSON.stringify(vendor) + ', ' + JSON.stringify(standard) + '));';
    const worker = await new Promise((resolve) => {
      const w = new Worker(URL.createObjectURL(new Blob([source], { type: 'text/javascript' })));
      const timer = setTimeout(() => { w.terminate(); resolve({ error: 'timeout' }); }, 8000);
      w.onmessage = (event) => { clearTimeout(timer); w.terminate(); resolve(event.data); };
      w.onerror = (event) => { clearTimeout(timer); resolve({ error: String(event.message || 'worker error') }); };
    });
    return JSON.stringify({ main, worker });
    """

    private struct FontHits: Decodable, Equatable {
        var chinese: [String]?
        var vendor: [String]?
        var standard: [String]?
        var error: String?
    }

    private struct FontProbe: Decodable {
        let main: FontHits
        let worker: FontHits
    }

    private final class Loader: NSObject, WKNavigationDelegate {
        var done = false
        var loaded = false
        var prepare: (@MainActor (WKWebpagePreferences) -> Void)?
        var navigationPrivacy: Bool?
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     preferences: WKWebpagePreferences,
                     decisionHandler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) {
            prepare?(preferences)
            navigationPrivacy = SPIPrivacyAdapter.navigationPrivacyEnabled(preferences)
            decisionHandler(.allow, preferences)
        }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loaded = true; done = true }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { done = true }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { done = true }
    }

    private func spin(until condition: () -> Bool, timeout: TimeInterval = 15) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    }

    /// 和 Runner 一样用配置工厂（公开适配器 + SPI 适配器）建环境的配置。
    private func makeOutput(_ profile: Profile) throws -> WebViewConfigurationFactory.Output {
        let privacy = CompositePrivacyAdapter([
            PublicAPIPrivacyAdapter(),
            SPIPrivacyAdapter(features: profile.spi, diagnostics: SPIDiagnostics()),
        ])
        let factory = WebViewConfigurationFactory(credentials: InMemoryCredentialStore(), privacy: privacy)
        return try factory.make(profile: profile, proxy: nil, processLanguages: profile.languages)
    }

    /// 在屏幕外窗口里的真实 WKWebView 上跑字体探测（WKWebView 不在窗口里时计时器会被节流，Worker 结果拿不到）。
    private func probeFonts(_ configuration: WKWebViewConfiguration) throws -> FontProbe {
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 800, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
        window.contentView = webView
        window.orderBack(nil)
        defer { window.close() }
        let loader = Loader()
        webView.navigationDelegate = loader
        webView.loadHTMLString("<!doctype html><meta charset=utf-8><body>live</body>", baseURL: URL(string: "https://live.safarier.invalid/"))
        spin(until: { loader.done })
        XCTAssertTrue(loader.done, "页面没有载入")

        var result: Result<Any, Error>?
        let arguments: [String: Any] = ["chinese": Array(Set(Self.chineseFonts + Self.assetAndUserFonts + Self.baseCJKFonts)).sorted(), "vendor": Self.vendorFonts, "standard": Self.standardFonts]
        webView.callAsyncJavaScript(Self.fontProbeScript, arguments: arguments, in: nil, in: .page) { result = $0 }
        spin(until: { result != nil })
        let json = try XCTUnwrap(try XCTUnwrap(result, "探测脚本超时").get() as? String)
        return try JSONDecoder().decode(FontProbe.self, from: Data(json.utf8))
    }

    // MARK: - 字体

    /// 英文 Profile 同时隐藏内置中文专用字体、下载资产和第三方字体。
    func testEnglishProfileHidesChineseSystemAssetsAndVendorFonts() throws {
        let english = Profile(name: "live-en", mode: .ephemeral, languages: ["en-US", "en"], timeZoneIdentifier: "Asia/Singapore")
        let output = try makeOutput(english)
        XCTAssertEqual(output.report[.fontAllowlist].name, "active", output.report[.fontAllowlist].summary)
        let probe = try probeFonts(output.configuration)
        for (thread, hits) in [("main", probe.main), ("worker", probe.worker)] {
            XCTAssertNil(hits.error, "\(thread)：\(hits.error ?? "")")
            XCTAssertEqual(hits.chinese, [], "\(thread) 检出了中文字体")
            XCTAssertEqual(hits.vendor, [], "\(thread) 检出了国产厂商字体")
            XCTAssertEqual(hits.standard, Self.standardFonts, "\(thread) 的英文标准字体不全")
            print("[live] en-US \(thread): Chinese system fonts, language assets and vendor fonts hidden")
        }
        let chinese = Profile(name: "live-zh", mode: .ephemeral, languages: ["zh-CN"], timeZoneIdentifier: "Asia/Singapore")
        let control = try probeFonts(try makeOutput(chinese).configuration)
        for hits in [control.main, control.worker] {
            XCTAssertTrue(Set(hits.chinese ?? []).isSuperset(of: Self.baseCJKFonts), "Chinese profiles must retain base fonts too")
        }
    }

    /// Profile.languages == [] 必须走进程英文首选语言；第二语言含中文也不能放行额外中文资产。
    func testSystemFollowingEnglishFiltersChineseFontsInRunner() throws {
        let profile = Profile(name: "live-system-en", mode: .ephemeral, languages: [])
        let document = try runProbe(profile, preferredLanguages: ["en-US", "zh-CN"])
        XCTAssertTrue(profile.languages.isEmpty)
        XCTAssertEqual(capability(document, .fontAllowlist), "active")
        for thread in ["main", "worker"] {
            let values = try observed(document, thread)
            XCTAssertEqual(values["language"] as? String, "en-US", thread)
            let fonts = try XCTUnwrap(values["fonts"] as? [String: Any])
            let detected = try XCTUnwrap(fonts["detected"] as? [String: Bool])
            for name in Self.chineseFonts + Self.assetAndUserFonts + Self.vendorFonts + Self.baseCJKFonts {
                XCTAssertEqual(detected[name], false, "\(thread) leaked \(name)")
            }
            for name in Self.standardFonts {
                XCTAssertEqual(detected[name], true, "\(thread) lost system font \(name)")
            }
            print("[live] follow-system en-US \(thread): standard fonts visible, Chinese fonts hidden")
        }
    }

    /// 从中文进程语言启动只有美国时区的环境，Runner 必须带英文参数重启；主线程和 Worker 都不能漏中文字体。
    func testUSConfiguredTimeZoneSetsEnglishAndHidesChineseFontsEndToEnd() throws {
        let server = try LoopbackHTTPServer(routes: [
            "/": .init(status: 200, headers: ["Content-Type": "text/html; charset=utf-8"], body: "<!doctype html><body>region probe</body>"),
        ])
        defer { server.stop() }
        spin(until: { server.port != nil }, timeout: 5)
        let port = try XCTUnwrap(server.port)
        let profile = Profile(name: "live-us-auto", mode: .ephemeral, timeZoneIdentifier: "America/New_York",
                              startURL: URL(string: "http://127.0.0.1:\(port)/"))
        let document = try runProbe(profile, preferredLanguages: ["zh-CN", "zh"])
        let languageHeader = try XCTUnwrap(server.requests.flatMap { $0.components(separatedBy: "\r\n") }
            .first { $0.lowercased().hasPrefix("accept-language:") })
        let headerValue = languageHeader.split(separator: ":", maxSplits: 1).last?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        XCTAssertTrue(headerValue.hasPrefix("en-us"), languageHeader)
        XCTAssertFalse(headerValue.contains("zh"), languageHeader)
        XCTAssertEqual(capability(document, .languages), "active")
        XCTAssertEqual(capability(document, .timeZone), "active")
        XCTAssertEqual(capability(document, .fontAllowlist), "active")
        for thread in ["main", "worker"] {
            let values = try observed(document, thread)
            XCTAssertEqual(values["language"] as? String, "en-US", thread)
            XCTAssertEqual(values["locale"] as? String, "en-US", thread)
            XCTAssertEqual(values["timeZone"] as? String, "America/New_York", thread)
            XCTAssertEqual(values["januaryOffsetMinutes"] as? Int, 300, thread)
            XCTAssertEqual(values["julyOffsetMinutes"] as? Int, 240, thread)
            let fonts = try XCTUnwrap(values["fonts"] as? [String: Any])
            let detected = try XCTUnwrap(fonts["detected"] as? [String: Bool])
            for name in Self.chineseFonts + Self.baseCJKFonts {
                XCTAssertEqual(detected[name], false, "\(thread) leaked \(name)")
            }
            for name in Self.standardFonts { XCTAssertEqual(detected[name], true, thread) }
            print("[live] US time zone \(thread): en-US, America/New_York, no Chinese font hits")
        }
    }

    // MARK: - 真实 Runner 探针

    /// 编好的 Safarier 可执行文件（`swift test` 和测试包一起编在同一个目录里）。
    private func safarierExecutable() throws -> URL {
        let url = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("Safarier")
        guard FileManager.default.isExecutableFile(atPath: url.path) else {
            throw XCTSkip("找不到 \(url.path)，先运行 swift build")
        }
        return url
    }

    /// 在临时元数据目录里建好环境，启动真实 Runner 的探针模式，返回它输出的 JSON。
    private func runProbe(_ profile: Profile, spi: SPIFeatures? = nil, preferredLanguages: [String]? = nil) throws -> [String: Any] {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("LiveMachineVerification-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let workspace = SafarierWorkspace(root: home)
        try workspace.profiles.insert(profile)
        let spec = workspace.runnerSpec(for: profile, probe: true, spiOverride: spi)

        let arguments = preferredLanguages.map { RunnerLaunchSpec.replacingAppleLanguages($0, in: spec.arguments()) } ?? spec.arguments()
        return try runDiagnostic(arguments, home: home, spec: spec)
    }

    private func runDiagnostic(_ arguments: [String], home: URL, spec: RunnerLaunchSpec? = nil) throws -> [String: Any] {
        let process = Process()
        process.executableURL = try safarierExecutable()
        process.arguments = arguments
        var base = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DYLD_") && !$0.key.hasPrefix("XCTest") }
        base["SAFARIER_HOME"] = home.path
        base.removeValue(forKey: "SAFARIER_DEVICE_CALIBRATION")
        process.environment = spec?.environment(inheriting: base) ?? base
        let stdout = Pipe()
        process.standardOutput = stdout
        let stderrURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        FileManager.default.createFile(atPath: stderrURL.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: stderrURL) }
        process.standardError = try FileHandle(forWritingTo: stderrURL)
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            if process.terminationStatus == 77 { return try XCTUnwrap(nil, "本机未授权，无法启动真实 Runner") }
            let stderr = try String(contentsOf: stderrURL, encoding: .utf8)
            return try XCTUnwrap(nil, "诊断退出码 \(process.terminationStatus)：\(stderr.suffix(600))")
        }
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func observed(_ document: [String: Any], _ thread: String) throws -> [String: Any] {
        let observed = try XCTUnwrap(document["observed"] as? [String: Any], "\(document["error"] ?? "没有 observed")")
        let value = try XCTUnwrap(observed[thread] as? [String: Any], thread)
        XCTAssertNil(value["error"], "\(thread)：\(value["error"] ?? "")")
        return value
    }

    private func capability(_ document: [String: Any], _ feature: PrivacyFeature) -> String {
        let capabilities = document["capabilities"] as? [String: Any]
        return (capabilities?[feature.rawValue] as? [String: Any])?["state"] as? String ?? "missing"
    }

    func testLocalSafariPageOnlyProducesAnUnreviewedDraftOnRequest() throws {
        _ = NSApplication.shared
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let file = root.appendingPathComponent("scripts/safari-display.html")
        let output = try makeOutput(Profile(name: "display-draft", mode: .ephemeral))
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: output.configuration)
        let loader = Loader()
        view.navigationDelegate = loader
        view.loadFileURL(file, allowingReadAccessTo: file)
        spin(until: { loader.done })
        guard loader.loaded, view.url == file else { return XCTFail("本地校准页没有载入") }
        var result: Result<Any, Error>?
        view.callAsyncJavaScript("""
            const output = document.querySelector('pre');
            if (output.textContent) throw Error('unexpected automatic measurement');
            document.querySelector('button').click();
            return output.textContent;
            """, arguments: [:], in: nil, in: .page) { result = $0 }
        spin(until: { result != nil })
        let draft = try XCTUnwrap(try XCTUnwrap(result).get() as? String)
        let sample = try XCTUnwrap(JSONDecoder().decode([SafariDisplaySample].self, from: Data(draft.utf8)).first)
        XCTAssertFalse(sample.isReviewedReference)
        XCTAssertTrue(sample.webKitBuild.isEmpty)
        XCTAssertTrue(sample.logicalSize.isEmpty)
        XCTAssertNil(sample.mode)
        XCTAssertNil(sample.advancedPrivacy)
        XCTAssertNil(sample.maxEDR)
        XCTAssertNotNil(sample.dpr)
    }

    func testDeviceCheckIsLocalAndIndependentOfWorkspace() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let server = try LoopbackHTTPServer(routes: [:])
        defer { server.stop() }
        spin(until: { server.port != nil })
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(try XCTUnwrap(server.port))/must-not-load"))
        let workspace = SafarierWorkspace(root: home)
        let existing = Profile(name: "must-not-read", mode: .persistent, startURL: url)
        try workspace.profiles.insert(existing)
        // 凭据迁移必读 proxies.json；若误走工作区入口，该文件会令解码失败。
        try Data("not-json".utf8).write(to: home.appendingPathComponent("proxies.json"))
        let before = try FileManager.default.contentsOfDirectory(atPath: home.path).sorted()
        let air = MacDeviceModel.macBookAir13M2
        for model: MacDeviceModel? in [nil, air, .macBookPro16M3Max, .macStudioM2Ultra, air, nil] {
            let doc = try runDiagnostic(["device", "check"] + (model.map { [$0.id] } ?? []), home: home)
            let target = try XCTUnwrap(doc["target"] as? [String: Any])
            let native = try XCTUnwrap(doc["native"] as? [String: Any])
            let env = try XCTUnwrap(doc["environment"] as? [String: Any])
            let page = try XCTUnwrap(doc["observed"] as? [String: Any])
            let checks = try XCTUnwrap(doc["checks"] as? [String: String])
            let evidence = try XCTUnwrap(native["evidence"] as? [String: Any])
            XCTAssertEqual(target["model"] as? String, model?.id)
            XCTAssertEqual(env["mode"] as? String, "ephemeral")
            XCTAssertNotNil(env["macOSBuild"] as? String)
            XCTAssertEqual(env["loadedWebKit"] as? String, SafarierWebKitInfo.engineBaseline().loadedWebKit)
            XCTAssertEqual((doc["targetSafari"] as? [String: String])?["status"], "unverified")
            let levels = try XCTUnwrap(doc["levels"] as? [String: String])
            XCTAssertFalse(levels.values.contains("safariVerified"))
            let privacy = try XCTUnwrap(doc["privacy"] as? [String: Any])
            XCTAssertEqual(privacy["configuration"] as? String, env["advancedPrivacy"] as? String)
            for name in ["canvas", "webgl", "audio"] {
                let item = try XCTUnwrap(privacy[name] as? [String: String])
                XCTAssertEqual(item["protectionEffect"], "unverified")
                if (page[name] as? [String: Any])?["readable"] as? Bool == true { XCTAssertEqual(item["function"], "readable") }
            }
            XCTAssertEqual(page["source"] as? String, "localWKWebView")
            XCTAssertEqual(checks["viewport"], "match")
            XCTAssertEqual(checks["outer"], "match")
            for key in ["cssDpr", "srcsetDpr"] {
                XCTAssertEqual(checks[key], "match", key)
                XCTAssertEqual(page[key] as? Int, page["dpr"] as? Int, key)
                XCTAssertEqual(levels[key], "pageVerified", key)
            }
            for (key, picture) in [("p3", "pictureP3"), ("hdr", "pictureHDR")] {
                XCTAssertEqual(page[picture] as? Bool, page[key] as? Bool, picture)
                XCTAssertEqual(checks[picture], checks[key], picture)
                XCTAssertEqual(levels[picture], levels[key], picture)
            }
            if env["navigationPrivacyEnabled"] as? Bool == true {
                XCTAssertEqual(checks["screen"], "privacyWindowSize")
                XCTAssertEqual(checks["available"], "privacyWindowSize")
            }
            if let model {
                let window = try XCTUnwrap(doc["window"] as? [String: Any])
                XCTAssertEqual(window["withinTargetWorkspace"] as? Bool, true)
                XCTAssertEqual(window["fullScreen"] as? Bool, false)
                XCTAssertEqual(window["matchesEstimate"] as? Bool, window["viewport"] as? [Int] == target["estimatedInitialViewport"] as? [Int])
                for name in ["dpr", "p3", "hdr"] { XCTAssertEqual(levels[name], "pageVerified") }
                for name in ["screen", "available"] where checks[name] == "privacyWindowSize" {
                    XCTAssertNotEqual(levels[name], "pageVerified")
                }
                XCTAssertEqual(Set(evidence.keys), ["screen", "available", "dpr", "p3", "hdr", "maxEDR", "currentEDR"])
                XCTAssertEqual(window["matchesProbeViewport"] as? Bool, true)
                XCTAssertEqual(page["viewport"] as? [Int], window["viewport"] as? [Int])
                if window["matchesEstimate"] as? Bool == true {
                    XCTAssertEqual(page["viewport"] as? [Int], target["estimatedInitialViewport"] as? [Int])
                }
                XCTAssertEqual(page["dpr"] as? Int, model.scale)
                XCTAssertEqual(page["p3"] as? Bool, model.displayP3)
                XCTAssertEqual(page["hdr"] as? Bool, model.displayHDR)
            } else {
                XCTAssertTrue(evidence.isEmpty)
                XCTAssertEqual(native["display"] as? String, "notRequested")
                XCTAssertEqual(checks["dpr"], "match")
                if (env["hostDisplay"] as? [String: Any])?["hdr"] is Bool { XCTAssertEqual(checks["hdr"], "match") }
            }
            let threads = try XCTUnwrap(page["threads"] as? [String: String])
            XCTAssertEqual(threads["language"], "match")
            if threads["fonts"] != "unsupported" { XCTAssertEqual(threads["fonts"], "match") }
            for key in ["profile", "process", "outbound", "spi", "capabilities"] { XCTAssertNil(doc[key]) }
            let json = String(decoding: try JSONSerialization.data(withJSONObject: doc), as: UTF8.self)
            for value in [existing.name, existing.id.uuidString, "must-not-load", "fingerprint", "userAgent", "renderer", "widths"] {
                XCTAssertFalse(json.contains(value))
            }
        }
        XCTAssertTrue(server.requests.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home.path).sorted(), before)
        XCTAssertEqual(try workspace.profiles.all(), [existing])
    }

    func testRunnerOffscreenAndEstimatedOrdinaryWindowAreDistinct() throws {
        let models: [MacDeviceModel?] = [.macBookAir13M2, .macBookPro16M3Max, .macStudioM2Ultra, nil]
        for model in models {
            let profile = Profile(name: "live-window", mode: .ephemeral, deviceModel: model?.id)
            for protected in [false, true] {
                let features = protected ? profile.spi : profile.spi.subtracting(.fingerprintingProtections)
                let doc = try runProbe(profile, spi: features)
                let geometry = try XCTUnwrap(doc["geometry"] as? [String: Any])
                let main = try observed(doc, "main")
                let size = model?.viewportSize ?? BrowserSession.defaultContentSize
                let offscreen = [Int(size.width), Int(size.height)]
                XCTAssertEqual(geometry["probeWindowSize"] as? [Int], offscreen)
                XCTAssertEqual(geometry["probeWebViewViewport"] as? [Int], offscreen)
                XCTAssertEqual(main["viewport"] as? [Int], offscreen)
                let fit = model.map { BrowserSession.ViewportFit.estimated(for: $0) }
                let expected = fit?.actual ?? BrowserSession.defaultContentSize
                XCTAssertEqual(geometry["browserFittedViewport"] as? [Int], [Int(expected.width), Int(expected.height)])
                XCTAssertEqual(geometry["hostDownscaled"] as? Bool, fit?.isScaled ?? false)
                if protected && capability(doc, .advancedPrivacyProtections) == "active" {
                    XCTAssertEqual((main["screen"] as? [Int]).map { Array($0.prefix(2)) }, offscreen)
                    XCTAssertEqual(main["availScreen"] as? [Int], offscreen)
                } else if let model, !protected {
                    XCTAssertEqual(main["screen"] as? [Int], [model.screenWidth, model.screenHeight, model.scale])
                    XCTAssertEqual(main["availScreen"] as? [Int], [model.availWidth, model.availHeight])
                }
            }
        }
    }

    func testDeviceResolutionAndImageSelectionAreIndependentOfReportedDPR() {
        let size = CGSize(width: 800, height: 600)
        let page: [String: Any] = ["dpr": 2.0, "cssDpr": 1.0, "srcsetDpr": NSNull()]
        let checks = DeviceCheck.checks(page: page, expected: ["dpr": 2], frame: size, viewport: size, privacy: true)
        XCTAssertEqual(checks["dpr"], "match")
        XCTAssertEqual(checks["cssDpr"], "different")
        XCTAssertEqual(checks["srcsetDpr"], "unverified")
        let levels = DeviceCheck.levels(specification: ["dpr": 2], native: [:], checks: checks, safari: ["dpr": "match"])
        XCTAssertNil(levels["cssDpr"])
        XCTAssertNil(levels["srcsetDpr"])
    }

    func testDevicePictureSelectionNeedsItsOwnEvidence() {
        let size = CGSize(width: 800, height: 600)
        let target = ["p3": true, "hdr": false]
        let page: [String: Any] = ["p3": true, "hdr": false, "pictureP3": false, "pictureHDR": NSNull()]
        let checks = DeviceCheck.checks(page: page, expected: target, frame: size, viewport: size, privacy: true)
        XCTAssertEqual(checks["pictureP3"], "different")
        XCTAssertEqual(checks["pictureHDR"], "unverified")
        let levels = DeviceCheck.levels(specification: target, native: [:], checks: checks, safari: ["p3": "match", "hdr": "match"])
        XCTAssertEqual(levels["p3"], "safariVerified")
        XCTAssertEqual(levels["hdr"], "safariVerified")
        XCTAssertNil(levels["pictureP3"])
        XCTAssertNil(levels["pictureHDR"])
    }

    /// 从页面第一次布局就选图，不能只验证 WebView 的像素比属性。
    func testDeviceRenderingInWindowTabAndPopup() throws {
        _ = NSApplication.shared
        let srgb = try XCTUnwrap(MacDeviceModel.presets.first { !$0.displayP3 })
        for model in [MacDeviceModel.macBookPro16M3Max, .macBookAir13M2, srgb] {
            try verifyRendering(for: model)
        }
    }

    private func verifyRendering(for model: MacDeviceModel) throws {
        let profile = Profile(name: "live-rendering", mode: .ephemeral, deviceModel: model.id)
        let diagnostics = SPIDiagnostics()
        let display = DeviceSimulation.installDisplayOverride(for: model, diagnostics: diagnostics)
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
        defer {
            DeviceSimulation.removeDisplayOverride()
            NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
        }
        var output = try makeOutput(profile)
        output.report.set(display, for: .displayCapabilities)
        let session = BrowserSession(profile: profile, output: output, outboundDescription: "直连", diagnostics: diagnostics)
        defer { for controller in session.openControllers { controller.window.close() } }
        let window = session.openWindow(url: nil, background: true)
        func verify(_ controller: BrowserWindowController, _ kind: String) throws {
            let label = "\(model.id) \(kind)"
            let view = controller.webView
            let loader = Loader()
            loader.prepare = output.prepareNavigationPreferences
            view.navigationDelegate = loader
            defer { view.navigationDelegate = controller }
            view.loadHTMLString(DeviceCheck.displayHTML, baseURL: ProbeController.blankBaseURL)
            spin(until: { loader.done })
            guard loader.loaded, view.url == ProbeController.blankBaseURL else { return XCTFail("本地图片页加载失败：\(label)") }
            XCTAssertEqual(loader.navigationPrivacy, true, label)
            var observed: [String: Any]?
            let script = "({ ...\(DeviceCheck.displayReadings), viewport: [innerWidth, innerHeight], hasOpener: !!window.opener })"
            view.evaluateJavaScript(script) { value, _ in observed = value as? [String: Any] }
            spin(until: { observed != nil })
            let readings = try XCTUnwrap(observed, label)
            XCTAssertEqual(readings["viewport"] as? [Int], [Int(view.bounds.width), Int(view.bounds.height)], label)
            XCTAssertEqual(readings["hasOpener"] as? Bool, controller.isPopup, label)
            for key in ["dpr", "cssDpr", "srcsetDpr"] {
                XCTAssertEqual(readings[key] as? Int, model.scale, "\(label) \(key)")
            }
            XCTAssertEqual(readings["p3"] as? Bool, model.displayP3, label)
            XCTAssertEqual(readings["hdr"] as? Bool, model.displayHDR, label)
            XCTAssertEqual(readings["pictureP3"] as? Bool, model.displayP3, label)
            XCTAssertEqual(readings["pictureHDR"] as? Bool, model.displayHDR, label)
        }
        try verify(window, "window")
        window.window.setContentSize(CGSize(width: 720, height: 460))
        window.window.layoutIfNeeded()
        let resized = window.window.frame
        let second = session.openWindow(url: nil, background: true)
        try verify(second, "second")
        XCTAssertEqual(window.window.frame, resized)
        XCTAssertEqual(second.viewportFit, window.viewportFit)
        try verify(session.openTab(in: window, url: nil, background: true), "tab")

        // 让 WebKit 交付真正的弹窗配置，不能拿普通窗口的配置模拟 opener 关系。
        var opened: Bool?
        let script = "!!window.open('about:blank', '_blank', 'width=\(model.screenWidth),height=\(model.screenHeight)')"
        second.webView.evaluateJavaScript(script) { value, _ in opened = value as? Bool }
        spin(until: { opened != nil })
        XCTAssertEqual(opened, true, model.id)
        let popup = try XCTUnwrap(session.openControllers.first(where: \.isPopup), model.id)
        XCTAssertFalse(second.tabs.contains(popup.window))
        XCTAssertTrue(popup.webView.configuration.websiteDataStore === second.webView.configuration.websiteDataStore)
        try verify(popup, "popup")
        XCTAssertLessThanOrEqual(popup.window.frame.width, model.availableSize.width)
        XCTAssertLessThanOrEqual(popup.window.frame.height, model.availableSize.height)
        try verify(window, "resized")
    }

    func testOrdinaryWindowsFitDeviceWorkArea() throws {
        _ = NSApplication.shared
        let model = MacDeviceModel.macBookAir13M2
        let profile = Profile(name: "live-window", mode: .ephemeral, spi: .defaultFeatures.subtracting(.fingerprintingProtections), deviceModel: model.id)
        let diagnostics = SPIDiagnostics()
        let display = DeviceSimulation.installDisplayOverride(for: model, diagnostics: diagnostics)
        // 其它用例可能已让 WebKit 缓存了屏幕信息；安装和撤销后都让它重新读取。
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
        defer {
            DeviceSimulation.removeDisplayOverride()
            NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
        }
        var output = try makeOutput(profile)
        output.report.set(display, for: .displayCapabilities)
        let session = BrowserSession(profile: profile, output: output, outboundDescription: "直连", diagnostics: diagnostics)
        defer { for controller in session.openControllers { controller.window.close() } }
        session.start(url: nil, background: true)
        let first = try XCTUnwrap(session.openControllers.first)
        for controller in [first, session.openWindow(url: nil, background: true)] {
            let view = controller.webView
            let loader = Loader()
            loader.prepare = output.prepareNavigationPreferences
            view.navigationDelegate = loader
            view.loadHTMLString(ProbeController.blankHTML, baseURL: ProbeController.blankBaseURL)
            spin(until: { loader.done })
            guard loader.done, view.url == ProbeController.blankBaseURL else { return XCTFail("内置空白页加载失败") }
            XCTAssertEqual(loader.navigationPrivacy, false)
            let frame = controller.window.frame
            var result: [Int]?
            view.evaluateJavaScript("[screenX, screenY, outerWidth, outerHeight, screen.availLeft, screen.availTop, screen.availWidth, screen.availHeight]") { value, _ in
                result = (value as? [NSNumber])?.map(\.intValue)
            }
            spin(until: { result != nil })
            let values = try XCTUnwrap(result)
            guard values.count == 8 else { return XCTFail("窗口几何字段缺失：\(values)") }
            XCTAssertEqual(Array(values[2...3]), [Int(frame.width), Int(frame.height)])
            XCTAssertEqual(Array(values[4...]), [0, model.menuBarHeight, model.availWidth, model.availHeight])
            XCTAssertGreaterThanOrEqual(values[0], values[4])
            XCTAssertGreaterThanOrEqual(values[1], values[5])
            XCTAssertLessThanOrEqual(values[0] + values[2], values[4] + values[6])
            XCTAssertLessThanOrEqual(values[1] + values[3], values[5] + values[7])
            XCTAssertEqual(controller.window.frame, frame)
        }
    }

    func testPrivacyGeometryRequiresActualNavigationEvidence() {
        let page: [String: Any] = ["screen": [800, 500], "available": [800, 500], "outer": [800, 448],
                                   "dpr": 1.0, "p3": false, "hdr": false]
        let target: [String: Any] = ["screen": [1512, 982], "available": [1512, 945], "dpr": 2, "p3": true, "hdr": false]
        func checks(_ enabled: Bool?, frame: CGSize = CGSize(width: 800, height: 500)) -> [String: String] {
            DeviceCheck.checks(page: page, expected: target, frame: frame,
                               viewport: CGSize(width: 800, height: 448), privacy: enabled)
        }
        XCTAssertEqual(checks(true)["screen"], "privacyWindowSize")
        XCTAssertEqual(checks(true)["outer"], "privacyWindowSize")
        XCTAssertEqual(checks(false)["outer"], "different")
        XCTAssertEqual(checks(nil)["outer"], "privacyUnknown")
        XCTAssertEqual(checks(nil, frame: CGSize(width: 800, height: 448))["outer"], "match")
        XCTAssertEqual(checks(nil)["screen"], "privacyUnknown")
        XCTAssertEqual(checks(false)["available"], "different")
        XCTAssertEqual(checks(true)["p3"], "different")
        XCTAssertEqual(checks(true)["dpr"], "different")
        XCTAssertEqual(checks(true)["hdr"], "match")
        XCTAssertEqual(checks(true)["colorDepth"], "unverified")
    }

    // MARK: - 原生高级隐私保护

    /// 只有测试的临时 WebView 使用未请求保护的对照组。检查配置和实际导航，二者都不代表页面效果。
    private func probeMedia(_ script: String, protected: Bool, arguments: [String: Any] = [:]) throws -> [String: Any] {
        _ = NSApplication.shared
        let features = protected ? SPIFeatures.defaultFeatures : SPIFeatures.defaultFeatures.subtracting(.fingerprintingProtections)
        let output = try makeOutput(Profile(name: "live-media", mode: .ephemeral, spi: features))
        XCTAssertEqual(output.report[.advancedPrivacyProtections].name, protected ? "active" : "notRequested")
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 800, height: 600),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let view = WKWebView(frame: window.contentLayoutRect, configuration: output.configuration)
        window.contentView = view
        window.orderBack(nil)
        defer { window.close() }
        let loader = Loader()
        loader.prepare = output.prepareNavigationPreferences
        view.navigationDelegate = loader
        view.loadHTMLString(ProbeController.blankHTML, baseURL: ProbeController.blankBaseURL)
        spin(until: { loader.done })
        guard loader.loaded, view.url == ProbeController.blankBaseURL else { return try XCTUnwrap(nil, "内置空白页加载失败") }
        XCTAssertEqual(loader.navigationPrivacy, protected)
        var measurement: Result<Any, Error>?
        view.callAsyncJavaScript(script, arguments: arguments, in: nil, in: .page) { measurement = $0 }
        spin(until: { measurement != nil })
        return try XCTUnwrap(try XCTUnwrap(measurement, "隐私探测超时").get() as? [String: Any])
    }

    func testCanvasWebGLAndAudioReadabilityWithAndWithoutPrivacy() throws {
        for protected in [false, true] {
            let page = try probeMedia(DeviceCheck.observeScript, protected: protected)
            for key in ["canvas", "webgl", "audio"] {
                let result = try XCTUnwrap(page[key] as? [String: Any], key)
                let state = try XCTUnwrap(result["status"] as? String)
                XCTAssertNotEqual(state, "exception", "\(key) afp=\(protected): \(result["reason"] ?? "unknown")")
                if state == "unsupported" { XCTAssertNil(result["readable"], key) }
                else {
                    XCTAssertEqual(state, "available", key)
                    XCTAssertEqual(result["readable"] as? Bool, true, key)
                }
                print("[live] afp=\(protected) \(key): \(state)")
            }
        }
    }

    /// 每组独立生成两次相同输入；只把分类返回给 XCTest，不传出像素或采样。
    private func verifyPrivacyEffect(_ api: String, script: String) throws {
        let probe = """
        const measure = async () => {
          \(script)
        };
        return { first: await measure(), second: await measure() };
        """
        for protected in [false, true] {
            let result = try probeMedia(probe, protected: protected, arguments: ["api": api])
            let first = try XCTUnwrap(result["first"] as? String)
            let second = try XCTUnwrap(result["second"] as? String)
            guard first == second else { return XCTFail("\(api) afp=\(protected) 两次测量结论不同") }
            if !protected {
                if first == "unsupported" { throw XCTSkip("\(api) 不可用，未验证原生保护效果") }
                guard first == "exact" else { return XCTFail("\(api) 对照组未精确还原输入：\(first)") }
            } else if api == "readPixels" && first == "exact" {
                throw XCTSkip("WebGL.readPixels 开关两组均精确还原输入，未观察到直接读回扰动；画布导出另测")
            } else {
                XCTAssertEqual(first, "perturbed", "\(api) 未确认原生保护效果")
            }
        }
    }

    /// 不透明整数色块避开字体、抗锯齿和透明度换算。WebGL 直接读帧缓冲，导出也不借用 2D Canvas。
    private static let pixelReadback = """
    const canvas = document.createElement('canvas');
    const side = canvas.width = canvas.height = 64;
    const gl = api !== 'getImageData';
    const ctx = gl ? canvas.getContext('webgl', {preserveDrawingBuffer: true}) : canvas.getContext('2d');
    if (!ctx) return 'unsupported';
    if (gl) { ctx.disable(ctx.DITHER); ctx.enable(ctx.SCISSOR_TEST); }
    const channel = i => 48 + i * 37 % 160;
    for (let i = 0; i < side * side; ++i) {
      const x = i % side, y = Math.floor(i / side);
      const r = channel(i), g = channel(i + 1), b = channel(i + 2);
      if (gl) {
        ctx.scissor(x, y, 1, 1);
        ctx.clearColor(r / 255, g / 255, b / 255, 1);
        ctx.clear(ctx.COLOR_BUFFER_BIT);
      } else {
        ctx.fillStyle = `rgb(${r},${g},${b})`;
        ctx.fillRect(x, y, 1, 1);
      }
    }
    const read = () => {
      if (!gl) return ctx.getImageData(0, 0, side, side).data;
      const data = new Uint8Array(side * side * 4);
      ctx.readPixels(0, 0, side, side, ctx.RGBA, ctx.UNSIGNED_BYTE, data);
      return data;
    };
    const expected = i => i % 4 === 3 ? 255 : channel(Math.floor(i / 4) + i % 4);
    if (api === 'webglExport') {
      // 无损导出后从纹理读回。先用原始帧校验同一路径，排除 readPixels 自身的变化。
      const direct = read();
      const image = await createImageBitmap(await new Promise(resolve => canvas.toBlob(resolve)), {imageOrientation: 'flipY'});
      const texture = ctx.createTexture();
      ctx.bindTexture(ctx.TEXTURE_2D, texture);
      ctx.texImage2D(ctx.TEXTURE_2D, 0, ctx.RGBA, side, side, 0, ctx.RGBA, ctx.UNSIGNED_BYTE, direct);
      ctx.bindFramebuffer(ctx.FRAMEBUFFER, ctx.createFramebuffer());
      ctx.framebufferTexture2D(ctx.FRAMEBUFFER, ctx.COLOR_ATTACHMENT0, ctx.TEXTURE_2D, texture, 0);
      if (read().some((v, i) => v !== expected(i) || v !== direct[i])) return 'ambiguous';
      ctx.texImage2D(ctx.TEXTURE_2D, 0, ctx.RGBA, ctx.RGBA, ctx.UNSIGNED_BYTE, image);
      image.close();
    }
    const data = read(), repeated = read();
    if (gl && (ctx.isContextLost() || ctx.getError() !== ctx.NO_ERROR)) return 'error';
    if (data.some((v, i) => v !== repeated[i])) return 'unstable';
    if (data.some((v, i) => Math.abs(v - expected(i)) > 8)) return 'invalid';
    return data.some((v, i) => v !== expected(i)) ? 'perturbed' : 'exact';
    """

    func testCanvasNativePrivacyReadback() throws {
        try verifyPrivacyEffect("getImageData", script: Self.pixelReadback)
    }

    func testWebGLNativePrivacyReadback() throws {
        try verifyPrivacyEffect("readPixels", script: Self.pixelReadback)
    }

    func testWebGLCanvasExportNativePrivacy() throws {
        try verifyPrivacyEffect("webglExport", script: Self.pixelReadback)
    }

    func testAudioNativePrivacyReadback() throws {
        // 不播放声音。同一采样率、单声道直通，输入可由二进制浮点精确表示。
        try verifyPrivacyEffect("audio", script: """
        if (typeof OfflineAudioContext === 'undefined') return 'unsupported';
        const frames = 4096, ctx = new OfflineAudioContext(1, frames, 44100);
        const source = ctx.createBufferSource();
        const buffer = ctx.createBuffer(1, frames, ctx.sampleRate);
        const sample = i => (i % 32 - 16) / 32;
        buffer.copyToChannel(Float32Array.from({length: frames}, (_, i) => sample(i)), 0);
        source.buffer = buffer;
        source.connect(ctx.destination);
        source.start();
        const data = (await ctx.startRendering()).getChannelData(0);
        if (data.length !== frames || data.some((v, i) => !Number.isFinite(v) || Math.abs(v - sample(i)) > 0.01)) return 'invalid';
        return data.some((v, i) => v !== sample(i)) ? 'perturbed' : 'exact';
        """)
    }

    // MARK: - 时区、语言、屏幕

    /// 真实 Runner（-AppleLanguages、TZ、引擎时区、屏幕模拟、机型像素比）：主线程和 Worker 的时区、UTC 偏移、语言都精确生效；
    /// Mac mini (M4) 的 devicePixelRatio 2、P3 色域生效。屏幕尺寸关闭高级隐私保护时是模拟显示器 1920×1080（可用 1920×1055）；
    /// 开启时和 Safari 一样报窗口尺寸（防止用屏幕尺寸做指纹）。
    func testRegionTimeZoneAndScreenGeometryEndToEnd() throws {
        let model = try XCTUnwrap(MacDeviceModel.preset("mac-mini-m4"))
        let profile = Profile(name: "live-geo", mode: .ephemeral, languages: ["en-US", "en"], timeZoneIdentifier: "Asia/Singapore", deviceModel: model.id)

        let protected = try runProbe(profile)
        let unprotected = try runProbe(profile, spi: SPIFeatures.defaultFeatures.subtracting(.fingerprintingProtections))
        XCTAssertTrue(["active", "unverified"].contains(capability(protected, .displayCapabilities)))
        for feature in [PrivacyFeature.timeZone, .languages, .deviceModel, .fontAllowlist] {
            XCTAssertEqual(capability(protected, feature), "active", feature.rawValue)
        }

        for (label, document) in [("afp", protected), ("no-afp", unprotected)] {
            for thread in ["main", "worker"] {
                let values = try observed(document, thread)
                let context = "\(label) \(thread)"
                XCTAssertEqual(values["timeZone"] as? String, "Asia/Singapore", context)
                XCTAssertEqual(values["timezoneOffsetMinutes"] as? Int, -480, context)
                XCTAssertEqual(values["januaryOffsetMinutes"] as? Int, -480, context)
                XCTAssertEqual(values["julyOffsetMinutes"] as? Int, -480, context)
                XCTAssertEqual(values["locale"] as? String, "en-US", context)
                XCTAssertEqual(values["language"] as? String, "en-US", context)
                // WebKit 和 Safari 一样只公开首选语言。
                XCTAssertEqual(values["languages"] as? [String], ["en-US"], context)
            }
            let main = try observed(document, "main")
            let display = try XCTUnwrap(main["display"] as? [String: Any], label)
            XCTAssertEqual(main["devicePixelRatio"] as? Int, model.scale, label)
            XCTAssertEqual(display["colorGamutP3"] as? Bool, true, label)
            XCTAssertEqual(display["dynamicRangeHigh"] as? Bool, false, "\(label)：Mac mini (M4) 的 4K 显示器是 SDR")
        }

        let screen = try observed(unprotected, "main")
        XCTAssertEqual(screen["screen"] as? [Int], [model.screenWidth, model.screenHeight, model.scale])
        XCTAssertEqual(screen["availScreen"] as? [Int], [model.availWidth, model.availHeight])

        let window = try XCTUnwrap((protected["geometry"] as? [String: Any])?["probeWindowSize"] as? [Int])
        let afpScreen = try observed(protected, "main")
        XCTAssertEqual(afpScreen["screen"] as? [Int], window + [model.scale], "高级隐私保护下 screen 报窗口尺寸")
        XCTAssertEqual(afpScreen["availScreen"] as? [Int], window)
    }
}
