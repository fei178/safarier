import AppKit
import SafarierCore
import SafarierWebKit

/// 只在独立 CLI 进程内使用。宿主条件在安装进程级覆盖之前取，不从页面结果倒推原生能力。
@MainActor
final class DeviceCheck {
    private let model: MacDeviceModel?
    private let host: [String: Any]
    private let display: DeviceSimulation.Verification?
    private let fit: BrowserSession.ViewportFit?
    var probeViewport: CGSize? { window?.viewport ?? fit?.actual }
    // 窗口对会话是 unowned；AppKit 可能在窗口关闭后才交付布局通知。
    private var windowSession: BrowserSession?
    private var window: WindowMeasurement?
    var dpr: DeviceSimulation.Verification?
    var navigationPrivacy: Bool?

    init(model: MacDeviceModel?, diagnostics: SPIDiagnostics) {
        self.model = model
        let screen = NSScreen.main ?? NSScreen.screens.first
        var conditions: [String: Any] = screen.map { screen in
            ["screen": Self.points(screen.frame.size), "available": Self.points(screen.visibleFrame.size),
             "dpr": screen.backingScaleFactor, "p3": screen.canRepresent(.p3),
             "maxEDR": screen.maximumPotentialExtendedDynamicRangeColorComponentValue,
             "currentEDR": screen.maximumExtendedDynamicRangeColorComponentValue]
        } ?? [:]
        switch DeviceSimulation.nativeVideoRange() {
        case .success(let range) where range == "SDR" || range == "HDR": conditions["hdr"] = range == "HDR"
        case .success: conditions["videoRangeStatus"] = "unknownRange"
        case .failure(let failure): conditions["videoRangeStatus"] = failure.isUnsupported ? "unavailable" : "failed"
        }
        host = conditions
        fit = model.map { BrowserSession.ViewportFit.estimated(for: $0) }
        display = model.map { DeviceSimulation.installDisplayOverrideWithEvidence(for: $0, diagnostics: diagnostics) }
    }

    private static func points(_ size: CGSize) -> [Int] { [Int(size.width), Int(size.height)] }

    private static var macOSBuild: String? {
        var size = 0
        guard sysctlbyname("kern.osversion", nil, &size, nil, 0) == 0 else { return nil }
        var value = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.osversion", &value, &size, nil, 0) == 0 else { return nil }
        return String(cString: value)
    }

    private static var macOSVersion: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
    }

    struct WindowMeasurement {
        let frame: CGRect
        let viewport: CGSize
        let toolbarVisible: Bool
        let fullScreen: Bool
        let inWorkspace: Bool?
    }

    /// 按浏览器的真实工具栏布局一次，不显示、不导航。离屏探针本身没有工具栏，不能代替这次测量。
    func measureWindow(profile: Profile, output: WebViewConfigurationFactory.Output, diagnostics: SPIDiagnostics) {
        guard let model, let fit else { return }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(profile.id.uuidString)
        let session = BrowserSession(profile: profile, output: output, outboundDescription: "", diagnostics: diagnostics,
                                     workspace: SafarierWorkspace(root: root), loginCredentials: InMemoryCredentialStore())
        windowSession = session
        let view = BrowserWebView(frame: CGRect(origin: .zero, size: fit.actual), configuration: output.configuration)
        let controller = BrowserWindowController(session: session, webView: view, contentSize: fit.actual)
        let ordinary = controller.window
        defer { ordinary.delegate = nil; ordinary.close() }
        controller.fitInitialViewport(to: model)
        ordinary.center()
        let frame = ordinary.frame
        let inWorkspace = ordinary.screen.flatMap { DeviceSimulation.displayWorkAreas(for: $0) }.map { areas in
            let mapped = BrowserWindowController.windowFrame(frame, from: areas.host, to: areas.target)
            return areas.host.contains(frame) && areas.target.size == model.availableSize && areas.target.contains(mapped)
        }
        window = WindowMeasurement(frame: frame, viewport: view.bounds.size, toolbarVisible: ordinary.toolbar?.isVisible == true,
                                   fullScreen: ordinary.styleMask.contains(.fullScreen), inWorkspace: inWorkspace)
    }

    private var target: [String: Any] {
        guard let model, let fit else { return ["source": "host"] }
        return ["source": "specification", "model": model.id, "name": model.name, "display": model.displayName,
                "screen": Self.points(model.screenSize), "available": Self.points(model.availableSize),
                "assumptions": ["menuBarPoints": model.menuBarHeight, "dock": "hidden", "brightness": "notMeasured"] as [String: Any],
                "recommendedViewport": Self.points(model.viewportSize), "estimatedInitialViewport": Self.points(fit.actual),
                "hostDownscaled": fit.isScaled, "dpr": model.scale, "p3": model.displayP3, "hdr": model.displayHDR,
                "maxEDR": model.maxEDRHeadroom, "currentEDR": model.currentEDRHeadroom]
    }

    func document(report: PrivacyCapabilityReport, frame: CGSize, viewport: CGSize,
                  observed: [String: Any]?, status: Int32) -> [String: Any] {
        let baseline = report.engineBaseline ?? SafarierWebKitInfo.engineBaseline()
        let build = Self.macOSBuild
        let environment: [String: Any] = [
            "macOS": ProcessInfo.processInfo.operatingSystemVersionString, "macOSBuild": build as Any? ?? NSNull(),
            "macOSVersion": Self.macOSVersion, "loadedWebKitEvidence": "WKWebViewBundle",
            "mappedSafariFamily": baseline.mappedSafariVersion as Any? ?? NSNull(),
            "loadedWebKit": baseline.loadedWebKit as Any? ?? NSNull(), "installedSafari": baseline.installedSafari as Any? ?? NSNull(),
            "safariStagedWebKit": baseline.safariStagedWebKit as Any? ?? NSNull(), "relationship": baseline.relationship.rawValue,
            "hostDisplay": host, "mode": "ephemeral", "advancedPrivacy": report[.advancedPrivacyProtections].name,
            "navigationPrivacyEnabled": navigationPrivacy as Any? ?? NSNull(),
        ]
        var evidence: [String: [String: String]] = [:]
        for verification in [display, dpr].compactMap({ $0 }) {
            for (key, item) in verification.evidence {
                var value = ["status": item.status, "expected": item.expected]
                value["observed"] = item.observed
                value["detail"] = item.detail
                evidence[key] = value
            }
        }
        let native: [String: Any] = [
            "display": (display?.state ?? .notRequested).name, "deviceModel": report[.deviceModel].name,
            "fontAllowlist": report[.fontAllowlist].name, "evidence": evidence,
        ]
        let target = self.target
        let expected = model == nil ? host : target
        let checks = observed.map { Self.checks(page: $0, expected: expected, frame: frame, viewport: viewport, privacy: navigationPrivacy) } ?? [:]
        var result: [String: Any] = [
            "status": status, "environment": environment, "target": target, "native": native,
            "offscreen": ["frame": Self.points(frame), "webView": Self.points(viewport)],
        ]
        if let window {
            result["window"] = [
                "frame": Self.points(window.frame.size), "viewport": Self.points(window.viewport),
                "toolbarVisible": window.toolbarVisible, "fullScreen": window.fullScreen,
                "withinTargetWorkspace": window.inWorkspace as Any? ?? NSNull(),
                "matchesEstimate": window.viewport == fit?.actual,
                "matchesProbeViewport": window.viewport == viewport,
            ] as [String: Any]
        }
        if let observed {
            result["observed"] = observed
            result["checks"] = checks
        } else {
            result["error"] = status == 2 ? "timeout" : status == 3 ? "navigationFailed" : "measurementFailed"
        }
        let reference = Self.reference(model: model, baseline: baseline, macOS: Self.macOSVersion, build: build,
                                       window: window, privacy: navigationPrivacy, page: checks["viewport"] == "match" ? observed : nil,
                                       path: ProcessInfo.processInfo.environment["SAFARIER_DEVICE_CALIBRATION"])
        result["targetSafari"] = reference.status
        let safariChecks = Self.compareSafari(reference.samples, page: observed ?? [:], checks: checks)
        if !safariChecks.isEmpty { result["safariChecks"] = safariChecks }
        var levels = Self.levels(specification: target, native: evidence, checks: checks, safari: safariChecks)
        if (observed?["threads"] as? [String: String])?["fonts"] == "match" { levels["fontConsistency"] = "pageVerified" }
        let configuration = report[.advancedPrivacyProtections].name
        if configuration == "active", navigationPrivacy == true { levels["advancedPrivacy"] = "nativeVerified" }
        result["levels"] = levels
        var privacy: [String: Any] = ["configuration": configuration, "navigationEnabled": navigationPrivacy as Any? ?? NSNull(),
                                      "effectEvidence": "requiresIndependentControl"]
        for key in ["canvas", "webgl", "audio"] {
            let api = observed?[key] as? [String: Any]
            let readable = api?["readable"] as? Bool
            let function = readable.map { $0 ? "readable" : "unreadable" } ?? (api?["status"] as? String ?? "unverified")
            privacy[key] = ["function": function, "protectionEffect": "unverified"]
        }
        result["privacy"] = privacy
        return result
    }

    /// 只读用户明确指定的本地样本。已安装 Safari、暂存框架和 UA 版本族都不是目标 Safari 进程的构建证据。
    static func reference(model: MacDeviceModel?, baseline: EngineBaselineDiagnostic, macOS: String, build: String?,
                          window: WindowMeasurement?, privacy: Bool?, page: [String: Any]?, path: String?)
        -> (status: [String: String], samples: [SafariDisplaySample]) {
        func missing(_ reason: String) -> ([String: String], [SafariDisplaySample]) {
            (["status": "unverified", "reason": reason], [])
        }
        guard let model, let path else { return missing("noMatchingDeviceAndBuildSample") }
        let url = URL(fileURLWithPath: path)
        let samples: [SafariDisplaySample]
        do {
            let file = try url.resourceValues(forKeys: [.isRegularFileKey, .volumeIsLocalKey])
            guard file.isRegularFile == true, file.volumeIsLocal == true else { return missing("notLocalSampleFile") }
            samples = try JSONDecoder().decode([SafariDisplaySample].self, from: Data(contentsOf: url))
        } catch is DecodingError { return missing("invalidSampleFile") }
        catch { return missing("unreadableSampleFile") }
        let reviewed = samples.filter { $0.isReviewedReference && $0.model == model.id }
        guard !reviewed.isEmpty else { return missing("noMatchingDeviceAndBuildSample") }
        guard let build, let engine = baseline.loadedWebKit, SafarierWebKitInfo.isWebKitBuild(engine) else {
            return missing("missingBuildEvidence")
        }
        let system = reviewed.filter { $0.macOS == macOS && $0.macOSBuild == build }
        guard !system.isEmpty else { return missing("systemBuildMismatch") }
        let exact = system.filter { $0.webKitBuild == engine }
        guard !exact.isEmpty else { return missing("webKitBuildMismatch") }
        let displays = exact.filter {
            $0.display == model.displayName && $0.logicalSize == points(model.screenSize) && $0.workspace == points(model.availableSize)
        }
        guard !displays.isEmpty else { return missing("displayConditionsMismatch") }
        guard let privacy, let window, window.inWorkspace == true,
              let viewport = page?["viewport"] as? [Int], viewport == points(window.viewport) else {
            return missing("unverifiedConditions")
        }
        let matches = displays.filter {
            $0.mode == .ephemeral && $0.advancedPrivacy == privacy && $0.fullScreen == window.fullScreen
                && $0.toolbarVisible == window.toolbarVisible && $0.viewport == viewport
        }
        guard !matches.isEmpty else { return missing("windowOrPrivacyMismatch") }
        return (["status": "matchingSample", "source": "targetSafari", "webKitEvidence": "safariProcess",
                 "webKitBuild": engine, "safariVersions": Set(matches.map(\.safariVersion)).sorted().joined(separator: ", ")], matches)
    }

    /// 同条件样本只为实际测到的项目提供证据；同一项有冲突时不择优取样。
    static func compareSafari(_ samples: [SafariDisplaySample], page: [String: Any], checks: [String: String]) -> [String: String] {
        guard !samples.isEmpty else { return [:] }
        var result = [String: String]()
        func compare<T: Equatable>(_ key: String, _ field: KeyPath<SafariDisplaySample, T?>) {
            let values = samples.compactMap { $0[keyPath: field] }
            guard let first = values.first, let actual = page[key] as? T else { return }
            guard values.allSatisfy({ $0 == first }) else { result[key] = "conflictingSamples"; return }
            result[key] = first == actual ? "match" : "different"
        }
        for (key, field) in [("screen", \SafariDisplaySample.screen), ("available", \.available)] where checks[key] == "match" {
            if samples.contains(where: { sample in
                guard sample.advancedPrivacy == true, let size = sample[keyPath: field] else { return false }
                return size == sample.viewport || size == sample.outer
            }) {
                result[key] = "unverifiedUnderPrivacy"
            } else {
                compare(key, field)
            }
        }
        compare("dpr", \.dpr)
        compare("p3", \.p3)
        compare("hdr", \.hdr)
        if checks["colorDepth"] == "internallyConsistent" {
            compare("colorDepth", \.colorDepth)
            compare("pixelDepth", \.pixelDepth)
        }
        return result
    }

    static func levels(specification: [String: Any], native: [String: [String: String]], checks: [String: String],
                       safari: [String: String]) -> [String: String] {
        var levels = [String: String]()
        for key in ["screen", "available", "dpr", "cssDpr", "srcsetDpr", "p3", "hdr", "pictureP3", "pictureHDR",
                    "maxEDR", "currentEDR", "colorDepth", "pixelDepth"] {
            if specification[key] != nil { levels[key] = "specification" }
            let status = native[key]?["status"]
            if status == "readbackMatch" || (key == "dpr" && status == "nativeMatch") { levels[key] = "nativeVerified" }
            if checks[key] == "match" { levels[key] = "pageVerified" }
            let verified = (key == "colorDepth" || key == "pixelDepth") ? checks["colorDepth"] == "internallyConsistent" : checks[key] == "match"
            if verified, safari[key] == "match" { levels[key] = "safariVerified" }
        }
        return levels
    }

    /// 只解释本次 WKWebView，不能把隐私收敛、缺少样本或不支持的查询当成模拟失败。
    static func checks(page: [String: Any], expected: [String: Any], frame: CGSize, viewport: CGSize,
                       privacy: Bool?) -> [String: String] {
        var checks: [String: String] = [:]
        func compare<T: Equatable>(_ key: String, _ value: T?) {
            guard let value, let actual = page[key] as? T else { checks[key] = "unverified"; return }
            checks[key] = actual == value ? "match" : "different"
        }
        compare("viewport", points(viewport))
        if privacy != false, frame != viewport, page["outer"] as? [Int] == points(viewport) {
            checks["outer"] = privacy == true ? "privacyWindowSize" : "privacyUnknown"
        } else {
            compare("outer", points(frame))
        }
        for key in ["screen", "available"] {
            if privacy == true, let size = page[key] as? [Int], size == points(frame) || size == points(viewport) {
                checks[key] = "privacyWindowSize"
            } else if privacy == false || (privacy == true && page[key] as? [Int] == expected[key] as? [Int]) {
                compare(key, expected[key] as? [Int])
            } else {
                checks[key] = privacy == nil ? "privacyUnknown" : "unverifiedUnderPrivacy"
            }
        }
        let scale = (expected["dpr"] as? NSNumber)?.doubleValue
        for key in ["dpr", "cssDpr", "srcsetDpr"] { compare(key, scale) }
        for (key, picture) in [("p3", "pictureP3"), ("hdr", "pictureHDR")] {
            compare(key, expected[key] as? Bool)
            compare(picture, expected[key] as? Bool)
        }
        if let depth = page["colorDepth"] as? Int, let pixel = page["pixelDepth"] as? Int {
            checks["colorDepth"] = depth > 0 && depth == pixel ? "internallyConsistent" : "inconsistent"
        } else { checks["colorDepth"] = "unverified" }
        return checks
    }

    // 让 WebKit 在解析页面时自行选图。所有机型和宿主用同一组透明图片，不向页面传入目标值。
    static let displayHTML: String = {
        let scales = Set(MacDeviceModel.presets.map(\.scale) + [1]).sorted()
        let rules = scales.map { "@media (resolution: \($0)dppx) { :root { --dpr: \($0) } }" }.joined()
        func image(_ size: Int) -> String {
            let svg = "<svg xmlns='http://www.w3.org/2000/svg' width='\(size)' height='\(size)'/>"
            return "data:image/svg+xml;base64,\(Data(svg.utf8).base64EncodedString())"
        }
        let sources = scales.map { "\(image($0))#\($0) \($0)x" }.joined(separator: ", ")
        // 基础档也要显式命中，不能把不支持的媒体查询算作 sRGB / SDR。
        func picture(_ feature: String, _ base: String, _ high: String) -> String {
            """
            <picture>
              <source media="(\(feature): \(high))" srcset="\(image(1))#\(high)">
              <source media="(\(feature): \(base))" srcset="\(image(1))#\(base)">
              <img alt="" id="\(feature)">
            </picture>
            """
        }
        return """
        <!doctype html><meta charset=utf-8><style>\(rules)</style><img alt="" id="resolution" srcset="\(sources)">
        \(picture("color-gamut", "srgb", "p3"))
        \(picture("dynamic-range", "standard", "high"))
        """
    }()

    static let displayReadings = """
    (() => {
      const media = (name, base, high) => matchMedia(`(${name}: ${high})`).matches ? true
        : matchMedia(`(${name}: ${base})`).matches ? false : null;
      const selected = id => {
        const img = document.getElementById(id);
        return img?.complete && img.naturalWidth === 1 && img.currentSrc ? new URL(img.currentSrc).hash.slice(1) : null;
      };
      const picture = (id, base, high) => {
        const value = selected(id);
        return value === high ? true : value === base ? false : null;
      };
      const cssDpr = Number(getComputedStyle(document.documentElement).getPropertyValue('--dpr')) || null;
      return { dpr: devicePixelRatio, cssDpr, srcsetDpr: Number(selected('resolution')) || null,
        p3: media('color-gamut', 'srgb', 'p3'), hdr: media('dynamic-range', 'standard', 'high'),
        pictureP3: picture('color-gamut', 'srgb', 'p3'), pictureHDR: picture('dynamic-range', 'standard', 'high') };
    })()
    """

    // 只在内置空白页临时创建画布、离线音频和 Worker。字体宽度只在页内比较，不导出样本或标识。
    static let observeScript = """
    const sample = () => {
      const result = { language: navigator.language, languages: Array.from(navigator.languages || []) };
      try {
        const canvas = typeof document === 'undefined' ? new OffscreenCanvas(16, 16) : document.createElement('canvas');
        const ctx = canvas.getContext('2d');
        if (ctx) result.widths = ['serif', 'sans-serif', 'monospace', 'system-ui'].map(f => {
          ctx.font = '24px ' + f;
          return ctx.measureText('Abc 012 中文').width;
        });
      } catch { result.fontError = true; }
      return result;
    };
    const main = sample();
    let worker;
    if (typeof Worker !== 'undefined') {
      const url = URL.createObjectURL(new Blob(['postMessage((' + sample.toString() + ')())'], {type: 'text/javascript'}));
      try {
        const w = new Worker(url);
        worker = await new Promise(resolve => {
          const timer = setTimeout(() => resolve({error: 'timeout'}), 5000);
          w.onmessage = e => { clearTimeout(timer); resolve(e.data); };
          w.onerror = () => { clearTimeout(timer); resolve({error: 'exception'}); };
        });
        w.terminate();
      } catch { worker = {error: 'exception'}; } finally { URL.revokeObjectURL(url); }
    }
    const same = (a, b) => a.length === b.length && a.every((value, i) => value === b[i]);
    const threads = { worker: worker ? worker.error || 'available' : 'unsupported', language: 'unverified', fonts: 'unverified' };
    if (worker && !worker.error) {
      threads.language = main.language === worker.language && same(main.languages, worker.languages) ? 'match' : 'different';
      threads.fonts = main.fontError || worker.fontError ? 'exception' : !main.widths || !worker.widths ? 'unsupported'
        : same(main.widths, worker.widths) ? 'match' : 'different';
    }
    const test = async operation => {
      try { return await operation(); } catch (e) { return {status: 'exception', reason: e.name}; }
    };
    const canvas = await test(() => {
      const ctx = document.createElement('canvas').getContext('2d');
      if (!ctx) return {status: 'unsupported'};
      ctx.fillRect(0, 0, 4, 4);
      return {status: 'available', readable: ctx.getImageData(0, 0, 4, 4).data.length === 64};
    });
    const webgl = await test(() => {
      const gl = document.createElement('canvas').getContext('webgl');
      if (!gl) return {status: 'unsupported'};
      gl.clear(gl.COLOR_BUFFER_BIT);
      gl.readPixels(0, 0, 1, 1, gl.RGBA, gl.UNSIGNED_BYTE, new Uint8Array(4));
      return {status: 'available', readable: !gl.isContextLost() && gl.getError() === gl.NO_ERROR};
    });
    const audio = await test(async () => {
      if (typeof OfflineAudioContext === 'undefined') return {status: 'unsupported'};
      const ctx = new OfflineAudioContext(1, 256, 44100);
      const buffer = await ctx.startRendering();
      const samples = buffer.getChannelData(0);
      return {status: 'available', readable: samples.length === ctx.length && samples.every(Number.isFinite)};
    });
    return { source: 'localWKWebView', screen: [screen.width, screen.height], available: [screen.availWidth, screen.availHeight],
      viewport: [innerWidth, innerHeight], outer: [outerWidth, outerHeight], ...\(displayReadings),
      colorDepth: screen.colorDepth, pixelDepth: screen.pixelDepth, threads, canvas, webgl, audio };
    """
}
