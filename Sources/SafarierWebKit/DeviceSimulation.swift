import WebKit
import SafarierCore

/// 机型模拟里 WebView 级别的部分：devicePixelRatio。窗口（视口）尺寸由 Runner 的窗口负责。
///
/// 原生引擎桥接提供设备像素比覆盖：devicePixelRatio、CSS 分辨率媒体查询、
/// 图片的 srcset 选择都跟着变，不需要往页面注入脚本（2026-10-24 本机实测 1x 屏幕上设成 2 后 devicePixelRatio = 2）。
/// 和其它原生引擎接口一样按名字动态调用，失败只降级。
@MainActor
public struct DeviceSimulation {
    public static let setter = SFRSymbolDecoder.decode([0x05, 0x29, 0x3F, 0x2E, 0x15, 0x2C, 0x3F, 0x28, 0x28, 0x33, 0x3E, 0x3F, 0x1E, 0x3F, 0x2C, 0x33, 0x39, 0x3F, 0x09, 0x39, 0x3B, 0x36, 0x3F, 0x1C, 0x3B, 0x39, 0x2E, 0x35, 0x28, 0x60])
    public static let getter = SFRSymbolDecoder.decode([0x05, 0x35, 0x2C, 0x3F, 0x28, 0x28, 0x33, 0x3E, 0x3F, 0x1E, 0x3F, 0x2C, 0x33, 0x39, 0x3F, 0x09, 0x39, 0x3B, 0x36, 0x3F, 0x1C, 0x3B, 0x39, 0x2E, 0x35, 0x28])

    public let model: MacDeviceModel
    public let diagnostics: SPIDiagnostics

    public init(model: MacDeviceModel, diagnostics: SPIDiagnostics) {
        self.model = model
        self.diagnostics = diagnostics
    }

    /// 仅描述原生层的证据，不代表网页已观测到相同的值。
    public struct Evidence: Codable, Equatable, Sendable {
        public let status: String
        public let expected: String
        public let observed: String?
        public let detail: String?
    }

    public struct Verification: Sendable {
        public let state: CapabilityState
        public let evidence: [String: Evidence]
    }

    /// 仅供本地检查在安装覆盖前读取。未知视频范围不能按 SDR 处理。
    public static func nativeVideoRange() -> Result<String, SPICallFailure> {
        SPIRuntimeBridge.readDisplay().map(\.videoRange)
    }

    /// 进程级显示配置必须在第一个 WKWebView 创建前安装。窗口布局仍然使用宿主机的真实几何。
    public static func installDisplayOverride(for model: MacDeviceModel, diagnostics: SPIDiagnostics) -> CapabilityState {
        installDisplayOverrideWithEvidence(for: model, diagnostics: diagnostics).state
    }

    public static func installDisplayOverrideWithEvidence(for model: MacDeviceModel, diagnostics: SPIDiagnostics) -> Verification {
        installDisplayOverrideWithEvidence(for: model, diagnostics: diagnostics, readDisplay: SPIRuntimeBridge.readDisplay)
    }

    static func installDisplayOverrideWithEvidence(
        for model: MacDeviceModel, diagnostics: SPIDiagnostics,
        readDisplay: () -> Result<SPIRuntimeBridge.DisplayReadback, SPICallFailure>
    ) -> Verification {
        let expected: [String: DisplayValue] = [
            "screen": .size(model.screenSize), "available": .size(model.availableSize),
            "p3": .p3(model.displayP3), "hdr": .range(model.displayHDR ? "HDR" : "SDR"),
            "maxEDR": .headroom(model.displayHDR ? model.maxEDRHeadroom : 1),
            "currentEDR": .headroom(model.displayHDR ? model.currentEDRHeadroom : 1)
        ]
        func failure(_ state: CapabilityState, _ error: SPICallFailure) -> Verification {
            Verification(state: state, evidence: expected.mapValues {
                Evidence(status: error.isUnsupported ? "unavailable" : "failed", expected: $0.text, observed: nil, detail: error.description)
            })
        }
        if case .failure(let error) = SPIRuntimeBridge.installDisplayOverride(
            p3: model.displayP3, hdr: model.displayHDR,
            maxHeadroom: model.maxEDRHeadroom, currentHeadroom: model.currentEDRHeadroom,
            screenWidth: Double(model.screenWidth), screenHeight: Double(model.screenHeight), availHeight: Double(model.availHeight)
        ) {
            diagnostics.record(L10n.text("display：安装失败（%@），保持真实屏幕", error.description))
            return failure(error.isUnsupported
                ? .unavailable(L10n.text("本机没有对应接口：%@", error.description))
                : .degraded(L10n.text("安装失败：%@", error.description)), error)
        }

        func rollback(_ reason: String) -> CapabilityState {
            removeDisplayOverride()
            let text = L10n.text("显示回读失败，已撤销覆盖：%@", reason)
            diagnostics.record(L10n.text("display：%@", text))
            return .degraded(text)
        }
        let readback: SPIRuntimeBridge.DisplayReadback
        switch readDisplay() {
        case .success(let value): readback = value
        case .failure(let error): return failure(rollback(error.description), error)
        }
        let screen = readback.screen
        let observed: [String: DisplayValue] = [
            "screen": .size(screen.frame.size), "available": .size(screen.visibleFrame.size),
            "p3": .p3(screen.p3.boolValue), "hdr": .range(readback.videoRange),
            "maxEDR": .headroom(screen.maxHeadroom), "currentEDR": .headroom(screen.currentHeadroom)
        ]
        var evidence = [String: Evidence]()
        var mismatches = [String]()
        for (key, target) in expected {
            let value = observed[key]!
            let status: String
            if case .size = target, !screen.simulatedGeometry.boolValue {
                // 主程序被刻意分流到真实屏幕，不能把宿主机尺寸当成引擎回读或不符。
                status = value == target ? "nativeMatch" : "installedOnly"
            } else if value == target {
                status = "readbackMatch"
            } else {
                status = "mismatch"
                mismatches.append(L10n.text("%@ 写入 %@ 后回读为 %@", key, target.text, value.text))
            }
            evidence[key] = Evidence(status: status, expected: target.text, observed: status == "installedOnly" ? nil : value.text, detail: nil)
        }
        if !mismatches.isEmpty {
            let state = rollback(mismatches.sorted().joined(separator: "; "))
            return Verification(state: state, evidence: evidence.mapValues {
                Evidence(status: $0.status == "mismatch" ? "mismatch" : "rolledBack", expected: $0.expected,
                         observed: $0.observed, detail: state.summary)
            })
        }
        let gamut = model.displayP3 ? L10n.text("P3 色域") : "sRGB"
        let range = model.displayHDR ? L10n.text("HDR（EDR 余量 %@）", format(model.maxEDRHeadroom)) : "SDR"
        let geometry = L10n.text("屏幕 %lld×%lld（可用 %lld×%lld）",
                                 model.screenWidth, model.screenHeight, model.availWidth, model.availHeight)
        let partial = evidence.values.contains { $0.status == "installedOnly" }
        let text = partial
            ? L10n.text("%@：%@、%@、%@（屏幕几何仅安装，未验证页面）", model.name, geometry, gamut, range)
            : L10n.text("%@：%@、%@、%@（NSScreen / AVPlayer 回读一致，未验证页面）", model.name, geometry, gamut, range)
        diagnostics.record(L10n.text("display：%@", text))
        return Verification(state: partial ? .unverified(text) : .active(text), evidence: evidence)
    }

    private enum DisplayValue: Equatable {
        case size(CGSize), p3(Bool), range(String), headroom(Double)

        @MainActor var text: String {
            switch self {
            case .size(let size): return "\(format(size.width))×\(format(size.height))"
            case .p3(let value): return String(value)
            case .range(let value): return value
            case .headroom(let value): return format(value)
            }
        }
    }

    public static func removeDisplayOverride() {
        SPIRuntimeBridge.removeDisplayOverride()
    }

    /// 宿主机主屏幕真实的可用区域：显示器模拟期间也不变，给窗口布局（初始窗口能放多大）用。
    public static var hostVisibleFrame: CGRect {
        SPIRuntimeBridge.hostVisibleFrame()
    }

    package static func displayWorkAreas(for screen: NSScreen) -> (host: CGRect, target: CGRect)? {
        SPIRuntimeBridge.displayWorkAreas(for: screen)
    }

    private static func format(_ value: Double) -> String {
        Int(exactly: value).map(String.init) ?? String(value)
    }

    public func apply(to webView: WKWebView) -> CapabilityState {
        applyWithEvidence(to: webView).state
    }

    public func applyWithEvidence(to webView: WKWebView) -> Verification {
        applyWithEvidence(to: webView) { SPIRuntimeBridge.getDouble(Self.getter, on: webView) }
    }

    func applyWithEvidence(to webView: WKWebView, readScale: () -> Result<Double, SPICallFailure>) -> Verification {
        // 断屏期间窗口可能暂时没有 screen，不能用上一块屏幕的比例或主屏幕推断原生一致。
        let backingScale = webView.window.flatMap { $0.screen == nil ? nil : Double($0.backingScaleFactor) }
        return applyPixelRatio(backingScale: backingScale, readScale: readScale) {
            SPIRuntimeBridge.setDouble($0, Self.setter, on: webView)
        }
    }

    func applyPixelRatio(
        backingScale: Double?, readScale: () -> Result<Double, SPICallFailure>,
        writeScale: (Double) -> Result<Void, SPICallFailure>
    ) -> Verification {
        let scale = Double(model.scale)
        // getter 返回的是覆盖值，不是页面 DPR。WebKit 用 0 表示跟随窗口，清除后也必须回读为 0。
        let native = backingScale == scale
        let desired = native ? 0 : scale
        let viewport = L10n.text("推荐视口 %lld×%lld", model.viewportWidth, model.viewportHeight)
        func result(_ state: CapabilityState, _ status: String, observed: Double? = nil, detail: String? = nil) -> Verification {
            diagnostics.record(L10n.text("device：%@", state.detail ?? state.name))
            let item = Evidence(status: status, expected: String(model.scale), observed: observed.map(Self.format), detail: detail)
            return Verification(state: state, evidence: ["dpr": item])
        }
        func matched() -> Verification {
            let text = native
                ? L10n.text("%@：%@，devicePixelRatio %lld（与宿主机像素比原生一致）", model.name, viewport, model.scale)
                : L10n.text("%@：%@，devicePixelRatio %lld（回读一致）", model.name, viewport, model.scale)
            return result(.active(text), native ? "nativeMatch" : "readbackMatch", observed: scale)
        }
        func readFailureText(_ failure: SPICallFailure) -> String {
            L10n.text("%@：%@，devicePixelRatio %lld（回读失败：%@）", model.name, viewport, model.scale, failure.description)
        }
        // 每次都看这个 WebView 的实际覆盖，不能靠窗口比例或上一次成功的状态短路。
        let previous = readScale()
        switch previous {
        case .success(desired): return matched()
        case .failure(let error) where !error.isUnsupported:
            return result(.degraded(readFailureText(error)), "failed", detail: error.description)
        case .failure(let error) where native:
            // 不知道是否残留覆盖，不能猜测原值、盲目清除或声称原生一致。
            return result(.unverified(readFailureText(error)), "unverified", detail: error.description)
        default: break
        }
        func restoreScale() -> String {
            let reason: String
            do {
                let original = try previous.get()
                try writeScale(original).get()
                let value = try readScale().get()
                if value == original { return L10n.text("已恢复原像素比覆盖 %@", Self.format(value)) }
                reason = L10n.text("%@ 写入 %@ 后回读为 %@", "DPR", Self.format(original), Self.format(value))
            } catch {
                reason = String(describing: error)
            }
            return L10n.text("无法确认原像素比覆盖已恢复：%@", reason)
        }
        if case .failure(let error) = writeScale(desired) {
            if error.isUnsupported {
                let text = L10n.text("%@：%@；本机 WebKit 没有像素比覆盖接口（%@）", model.name, viewport, error.description)
                return result(.unavailable(text), "unavailable", detail: error.description)
            }
            // setter 抛异常前可能已经改过值；不能直接声称仍在跟随屏幕。
            let text = L10n.text("%@：%@；像素比覆盖调用失败（%@）", model.name, viewport, error.description) + "; " + restoreScale()
            return result(.degraded(text), "failed", detail: text)
        }
        switch readScale() {
        case .success(desired): return matched()
        case .success(let value):
            let text = L10n.text("%@ 写入 %@ 后回读为 %@", "DPR", Self.format(desired), Self.format(value)) + "; " + restoreScale()
            return result(.degraded(text), "mismatch", observed: value == 0 ? backingScale : value, detail: text)
        case .failure(let error):
            if error.isUnsupported, case .failure = previous {
                return result(.unverified(readFailureText(error)), "installedOnly", detail: error.description)
            }
            let text = readFailureText(error) + "; " + restoreScale()
            if error.isUnsupported { return result(.unverified(text), "unverified", detail: text) }
            return result(.degraded(text), "failed", detail: text)
        }
    }
}
