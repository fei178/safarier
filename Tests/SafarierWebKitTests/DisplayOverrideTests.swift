import XCTest
import AppKit
import WebKit
import SafarierCore
@testable import SafarierWebKit

/// 屏幕能力模拟：替换的是进程级的 NSScreen / AVPlayer 查询，每个用例结束都要撤销。
@MainActor
final class DisplayOverrideTests: XCTestCase {
    private var screen: NSScreen!
    private var original: SPIRuntimeBridge.DisplayReadback!
    private var hostFrame: NSRect { original.screen.frame }
    private var hostVisibleFrame: NSRect { original.screen.visibleFrame }

    override func setUp() async throws {
        DeviceSimulation.removeDisplayOverride()
        screen = try XCTUnwrap(NSScreen.main)
        original = try SPIRuntimeBridge.readDisplay().get()
    }

    override func tearDown() async throws {
        DeviceSimulation.removeDisplayOverride()
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
    }

    private func assertRestored() throws {
        let restored = try SPIRuntimeBridge.readDisplay().get()
        XCTAssertFalse(restored.screen.simulatedGeometry.boolValue)
        XCTAssertNil(DeviceSimulation.displayWorkAreas(for: screen))
        XCTAssertEqual(restored.screen.frame, hostFrame)
        XCTAssertEqual(restored.screen.visibleFrame, hostVisibleFrame)
        XCTAssertEqual(restored.screen.p3.boolValue, original.screen.p3.boolValue)
        XCTAssertEqual(restored.screen.maxHeadroom, original.screen.maxHeadroom)
        XCTAssertEqual(restored.screen.currentHeadroom, original.screen.currentHeadroom)
        XCTAssertEqual(restored.videoRange, original.videoRange)
    }

    func testMacBookProGetsP3AndHDRThenRestores() throws {
        let result = DeviceSimulation.installDisplayOverrideWithEvidence(for: .macBookPro16M3Max, diagnostics: SPIDiagnostics())
        XCTAssertEqual(result.state.name, "active", result.state.summary)
        XCTAssertEqual(result.evidence.compactMapValues(\.observed), [
            "screen": "1728×1117", "available": "1728×1080", "p3": "true", "hdr": "HDR", "maxEDR": "16", "currentEDR": "2"
        ])
        XCTAssertTrue(result.evidence.values.allSatisfy { $0.status == "readbackMatch" && $0.expected == $0.observed })
        XCTAssertTrue(screen.canRepresent(.p3))
        XCTAssertTrue(screen.canRepresent(.sRGB))
        XCTAssertEqual(screen.maximumPotentialExtendedDynamicRangeColorComponentValue, 16)
        XCTAssertEqual(screen.maximumExtendedDynamicRangeColorComponentValue, 2)

        DeviceSimulation.removeDisplayOverride()
        try assertRestored()
    }

    /// 非 HDR 机型报 SDR：不管宿主机是不是 XDR 屏，EDR 余量都是 1、视频范围都是 SDR。
    func testMacBookAirGetsP3AndSDREvenOnHDRHost() {
        let result = DeviceSimulation.installDisplayOverrideWithEvidence(for: .macBookAir13M2, diagnostics: SPIDiagnostics())
        XCTAssertEqual(result.state.name, "active")
        XCTAssertTrue(screen.canRepresent(.p3))
        XCTAssertEqual(screen.maximumPotentialExtendedDynamicRangeColorComponentValue, 1)
        XCTAssertEqual(screen.maximumExtendedDynamicRangeColorComponentValue, 1)
        XCTAssertEqual(result.evidence["hdr"]?.observed, "SDR")
        XCTAssertEqual(result.evidence["maxEDR"]?.observed, "1")
        XCTAssertEqual(result.evidence["currentEDR"]?.observed, "1")
    }

    /// Mac Studio 按接 Studio Display（5K Retina、P3、SDR）算。
    func testMacStudioWithStudioDisplayGetsP3AndSDR() throws {
        XCTAssertEqual(DeviceSimulation.installDisplayOverride(for: .macStudioM2Ultra, diagnostics: SPIDiagnostics()).name, "active")
        XCTAssertTrue(screen.canRepresent(.p3))
        XCTAssertEqual(try SPIRuntimeBridge.readDisplay().get().videoRange, "SDR")
    }

    /// 接 1080p 普通显示器的 Mac mini：不报 P3，sRGB 照常。
    func testSRGBModelHidesP3() throws {
        let mini = try XCTUnwrap(MacDeviceModel.preset("mac-mini-m2"))
        let result = DeviceSimulation.installDisplayOverrideWithEvidence(for: mini, diagnostics: SPIDiagnostics())
        XCTAssertEqual(result.state.name, "active")
        XCTAssertFalse(screen.canRepresent(.p3))
        XCTAssertTrue(screen.canRepresent(.sRGB))
        XCTAssertEqual(result.evidence["p3"]?.observed, "false")
        XCTAssertEqual(result.evidence["hdr"]?.observed, "SDR")
    }

    func testReinstallingReplacesPreviousOverride() throws {
        _ = DeviceSimulation.installDisplayOverride(for: .macBookPro16M3Max, diagnostics: SPIDiagnostics())
        _ = DeviceSimulation.installDisplayOverride(for: .macBookAir13M2, diagnostics: SPIDiagnostics())
        XCTAssertTrue(screen.canRepresent(.p3))
        XCTAssertEqual(try SPIRuntimeBridge.readDisplay().get().videoRange, "SDR", "换成 MacBook Air 后不应再报 HDR")
    }

    func testHostGeometryIsNotMistakenForSimulatedReadback() {
        let result = DeviceSimulation.installDisplayOverrideWithEvidence(for: .macBookPro16M3Max, diagnostics: SPIDiagnostics()) {
            SPIRuntimeBridge.readDisplay().map { value in
                var host = value
                host.screen.simulatedGeometry = false
                host.screen.visibleFrame.size.height -= 1
                return host
            }
        }
        XCTAssertEqual(result.state.name, "unverified")
        XCTAssertEqual(result.evidence["screen"]?.status, "nativeMatch")
        XCTAssertEqual(result.evidence["available"]?.status, "installedOnly")
        XCTAssertNil(result.evidence["available"]?.observed)
        XCTAssertEqual(result.evidence["p3"]?.status, "readbackMatch")
        XCTAssertEqual(screen.visibleFrame.size, MacDeviceModel.macBookPro16M3Max.availableSize)
    }

    func testReadbackMismatchesRestoreAllDisplayQueries() throws {
        let changes: [(String, (inout SPIRuntimeBridge.DisplayReadback) -> Void)] = [
            ("screen", { $0.screen.frame.size.width -= 1 }),
            ("available", { $0.screen.visibleFrame.size.height -= 1 }),
            ("p3", { $0.screen.p3 = false }),
            ("hdr", { $0.videoRange = "SDR" }),
            ("maxEDR", { $0.screen.maxHeadroom = $0.screen.maxHeadroom.nextUp }),
            ("currentEDR", { $0.screen.currentHeadroom = $0.screen.currentHeadroom.nextDown })
        ]
        for (key, change) in changes {
            let diagnostics = SPIDiagnostics()
            let result = DeviceSimulation.installDisplayOverrideWithEvidence(for: .macBookPro16M3Max, diagnostics: diagnostics) {
                SPIRuntimeBridge.readDisplay().map { value in
                    var wrong = value
                    change(&wrong)
                    return wrong
                }
            }
            XCTAssertEqual(result.state.name, "degraded")
            XCTAssertEqual(result.evidence[key]?.status, "mismatch")
            XCTAssertTrue(result.evidence.filter { $0.key != key }.values.allSatisfy { $0.status == "rolledBack" })
            XCTAssertTrue(result.state.summary.contains(key))
            XCTAssertTrue(diagnostics.entries.contains { $0.contains(key) })
            try assertRestored()
        }
    }

    func testReadbackErrorRestoresDisplayAndReportsCause() throws {
        let result = DeviceSimulation.installDisplayOverrideWithEvidence(for: .macBookAir13M2, diagnostics: SPIDiagnostics()) {
            .failure(.exception("AVPlayer readback"))
        }
        XCTAssertEqual(result.state.name, "degraded")
        XCTAssertTrue(result.state.summary.contains("AVPlayer readback"))
        XCTAssertTrue(result.evidence.values.allSatisfy { $0.status == "failed" && $0.observed == nil })
        try assertRestored()
    }

    private func simulation(scale: Int) -> DeviceSimulation {
        let model = MacDeviceModel(id: "test", name: "test", chip: "test", cpuCores: 1, gpuCores: 1,
                                   viewportWidth: 400, viewportHeight: 300, scale: scale)
        return DeviceSimulation(model: model, diagnostics: SPIDiagnostics())
    }

    func testPixelRatioRestoringInitialOverrideReturnsToWindowScale() async throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let webView = WKWebView()
        window.contentView = webView
        window.orderFront(nil)
        let native = Int(window.backingScaleFactor)
        let other = native == 2 ? 1 : 2
        XCTAssertEqual(try SPIRuntimeBridge.getDouble(DeviceSimulation.getter, on: webView).get(), 0)
        for target in [other, native] {
            let result = simulation(scale: target).applyWithEvidence(to: webView)
            XCTAssertEqual(result.evidence["dpr"]?.status, target == native ? "nativeMatch" : "readbackMatch")
            let stored = try SPIRuntimeBridge.getDouble(DeviceSimulation.getter, on: webView).get()
            XCTAssertEqual(stored, target == native ? 0 : Double(target))
            let observed = try await webView.evaluateJavaScript("window.devicePixelRatio")
            XCTAssertEqual(observed as? Int, target)
        }
    }

    func testPixelRatioNativeMatchSkipsOverride() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let webView = WKWebView()
        window.contentView = webView
        let native = Int(window.backingScaleFactor)
        var reads = 0
        let result = simulation(scale: native).applyWithEvidence(to: webView) {
            reads += 1
            return .success(0)
        }
        XCTAssertEqual(reads, 1, "原生一致也要检查旧覆盖，不应有写后回读")
        XCTAssertEqual(result.evidence["dpr"]?.status, "nativeMatch")
        XCTAssertEqual(result.evidence["dpr"]?.observed, String(native))
    }

    func testPixelRatioTracksBothScreenScalesWithoutRepeatedWrites() {
        for target in [1, 2] {
            let simulation = simulation(scale: target)
            let native = Double(target), other = native == 2 ? 1.0 : 2.0
            var stored = 0.0
            var writes: [Double] = []
            func apply(_ backing: Double?, status: String) {
                let result = simulation.applyPixelRatio(backingScale: backing, readScale: { .success(stored) }) {
                    stored = $0
                    writes.append($0)
                    return .success(())
                }
                XCTAssertEqual(result.state.name, "active")
                XCTAssertEqual(result.evidence["dpr"]?.status, status)
                XCTAssertEqual(result.evidence["dpr"]?.observed, String(target))
            }
            apply(native, status: "nativeMatch")
            XCTAssertTrue(writes.isEmpty)
            apply(other, status: "readbackMatch")
            apply(other, status: "readbackMatch")
            apply(nil, status: "readbackMatch")
            XCTAssertEqual(writes, [native])
            apply(native, status: "nativeMatch")
            apply(native, status: "nativeMatch")
            XCTAssertEqual(writes, [native, 0])
            stored = other // 不能只看窗口比例；这次已有一份冲突的覆盖。
            apply(native, status: "nativeMatch")
            apply(other, status: "readbackMatch")
            XCTAssertEqual(writes, [native, 0, 0, native])
        }
    }

    func testPixelRatioNativeScaleNeedsEvidenceOfClearedOverride() {
        let simulation = DeviceSimulation(model: .macBookPro16M3Max, diagnostics: SPIDiagnostics())
        let missing = simulation.applyPixelRatio(backingScale: 2, readScale: { .failure(.missingSelector("getter")) }) { _ in
            XCTFail("原覆盖未知时不能盲目清除")
            return .success(())
        }
        XCTAssertEqual(missing.state.name, "unverified")
        XCTAssertEqual(missing.evidence["dpr"]?.status, "unverified")
        XCTAssertNil(missing.evidence["dpr"]?.observed)
        var writes: [Double] = []
        let failed = simulation.applyPixelRatio(backingScale: 2, readScale: { .success(2) }) {
            writes.append($0)
            return .success(())
        }
        XCTAssertEqual(writes, [0, 2])
        XCTAssertEqual(failed.state.name, "degraded")
        XCTAssertEqual(failed.evidence["dpr"]?.status, "mismatch")
    }

    func testPixelRatioSetterExceptionRestoresAndVerifiesPreviousValue() {
        let simulation = DeviceSimulation(model: .macBookPro16M3Max, diagnostics: SPIDiagnostics())
        var stored = 1.0
        var reads = 0
        let result = simulation.applyPixelRatio(backingScale: 1, readScale: {
            reads += 1
            return .success(stored)
        }) {
            stored = $0
            return $0 == 2 ? .failure(.exception("DPR setter")) : .success(())
        }
        XCTAssertEqual(stored, 1)
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(result.state.name, "degraded")
        XCTAssertTrue(result.state.summary.contains("DPR setter"))
        XCTAssertEqual(result.evidence["dpr"]?.status, "failed")
        XCTAssertNil(result.evidence["dpr"]?.observed)
    }

    func testPixelRatioMissingReadbackRestoresKnownOverrideWithoutReportingMatch() {
        var writes: [Double] = []
        var reads = 0
        let result = simulation(scale: 2).applyPixelRatio(backingScale: 2, readScale: {
            reads += 1
            return reads == 1 ? .success(1) : .failure(.missingSelector("getter"))
        }) {
            writes.append($0)
            return .success(())
        }
        XCTAssertEqual(writes, [0, 1])
        XCTAssertEqual(reads, 3)
        XCTAssertEqual(result.state.name, "unverified")
        XCTAssertEqual(result.evidence["dpr"]?.status, "unverified")
        XCTAssertNil(result.evidence["dpr"]?.observed)
        XCTAssertTrue(result.state.summary.contains(L10n.text("无法确认原像素比覆盖已恢复：%@", "getter")))
    }

    func testPixelRatioReportsFailedRollbackSeparatelyFromTheReadbackError() {
        var writes: [Double] = []
        let result = simulation(scale: 2).applyPixelRatio(backingScale: 1, readScale: {
            writes.isEmpty ? .success(1) : .failure(.exception("readback failed"))
        }) {
            writes.append($0)
            return $0 == 1 ? .failure(.exception("rollback failed")) : .success(())
        }
        XCTAssertEqual(writes, [2, 1])
        XCTAssertEqual(result.state.name, "degraded")
        XCTAssertTrue(result.state.summary.contains("readback failed"))
        XCTAssertTrue(result.state.summary.contains("rollback failed"))
        XCTAssertNil(result.evidence["dpr"]?.observed)
    }

    func testPixelRatioReadbackEvidence() throws {
        let webView = WKWebView()
        let simulation = DeviceSimulation(model: .macBookPro16M3Max, diagnostics: SPIDiagnostics())
        let result = simulation.applyWithEvidence(to: webView)
        if result.state.name == "unavailable" { throw XCTSkip(result.state.summary) }
        XCTAssertEqual(result.evidence["dpr"]?.status, "readbackMatch")
        XCTAssertEqual(result.evidence["dpr"]?.observed, "2")
        let unreadable = simulation.applyWithEvidence(to: webView) { .failure(.missingSelector("getter")) }
        XCTAssertEqual(unreadable.state.name, "unverified")
        XCTAssertEqual(unreadable.evidence["dpr"]?.status, "installedOnly")
        XCTAssertNil(unreadable.evidence["dpr"]?.observed)
        XCTAssertEqual(unreadable.evidence["dpr"]?.detail, "getter")
    }

    func testPixelRatioOriginalReadExceptionLeavesOverrideUntouched() throws {
        let webView = WKWebView()
        try SPIRuntimeBridge.setDouble(1, DeviceSimulation.setter, on: webView).get()
        let simulation = DeviceSimulation(model: .macBookPro16M3Max, diagnostics: SPIDiagnostics())
        var reads = 0
        let result = simulation.applyWithEvidence(to: webView) {
            reads += 1
            return .failure(.exception("DPR original"))
        }
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(result.state.name, "degraded")
        XCTAssertEqual(result.evidence["dpr"]?.status, "failed")
        XCTAssertNil(result.evidence["dpr"]?.observed)
        XCTAssertTrue(result.state.summary.contains("DPR original"))
        XCTAssertTrue(simulation.diagnostics.entries.contains { $0.contains("DPR original") })
        XCTAssertEqual(try SPIRuntimeBridge.getDouble(DeviceSimulation.getter, on: webView).get(), 1)
    }

    func testPixelRatioUnsupportedGetterDoesNotMaskReadbackException() throws {
        let webView = WKWebView()
        let simulation = DeviceSimulation(model: .macBookPro16M3Max, diagnostics: SPIDiagnostics())
        var reads = 0
        let result = simulation.applyWithEvidence(to: webView) {
            reads += 1
            return reads == 1 ? .failure(.missingSelector("getter")) : .failure(.exception("DPR readback"))
        }
        XCTAssertEqual(result.state.name, "degraded")
        XCTAssertEqual(result.evidence["dpr"]?.status, "failed")
        XCTAssertTrue(result.state.summary.contains("DPR readback"))
        XCTAssertTrue(simulation.diagnostics.entries.contains { $0.contains("DPR readback") })
        XCTAssertEqual(try SPIRuntimeBridge.getDouble(DeviceSimulation.getter, on: webView).get(), 2, "原值未知时不能猜测清除值")
    }

    func testPixelRatioMismatchRestoresOnlyAffectedWebView() throws {
        let webView = WKWebView()
        let other = WKWebView()
        let simulation = DeviceSimulation(model: .macBookPro16M3Max, diagnostics: SPIDiagnostics())
        let otherResult = simulation.applyWithEvidence(to: other)
        if otherResult.state.name == "unavailable" { throw XCTSkip(otherResult.state.summary) }
        try SPIRuntimeBridge.setDouble(1, DeviceSimulation.setter, on: webView).get()
        let original = try SPIRuntimeBridge.getDouble(DeviceSimulation.getter, on: webView).get()
        var reads = 0
        let mismatch = simulation.applyWithEvidence(to: webView) {
            reads += 1
            let actual = SPIRuntimeBridge.getDouble(DeviceSimulation.getter, on: webView)
            if reads == 2 {
                XCTAssertEqual(try? actual.get(), 2)
                return .success(1.5)
            }
            return actual
        }
        XCTAssertEqual(mismatch.state.name, "degraded")
        XCTAssertEqual(mismatch.evidence["dpr"]?.status, "mismatch")
        XCTAssertEqual(mismatch.evidence["dpr"]?.observed, "1.5")
        XCTAssertEqual(reads, 3, "写回原值后要再次核验")
        XCTAssertEqual(try SPIRuntimeBridge.getDouble(DeviceSimulation.getter, on: webView).get(), original)
        XCTAssertEqual(try SPIRuntimeBridge.getDouble(DeviceSimulation.getter, on: other).get(), 2)
    }

    func testPixelRatioReadbackErrorRestoresOriginalValue() throws {
        let webView = WKWebView()
        let simulation = DeviceSimulation(model: .macBookPro16M3Max, diagnostics: SPIDiagnostics())
        let original = try SPIRuntimeBridge.getDouble(DeviceSimulation.getter, on: webView).get()
        var reads = 0
        let failed = simulation.applyWithEvidence(to: webView) {
            reads += 1
            if reads == 2 { return .failure(.exception("DPR readback")) }
            return SPIRuntimeBridge.getDouble(DeviceSimulation.getter, on: webView)
        }
        XCTAssertEqual(failed.state.name, "degraded")
        XCTAssertEqual(failed.evidence["dpr"]?.status, "failed")
        XCTAssertTrue(failed.state.summary.contains("DPR readback"))
        XCTAssertEqual(try SPIRuntimeBridge.getDouble(DeviceSimulation.getter, on: webView).get(), original)
    }

    // MARK: - 显示器几何（Issue #1）

    /// 安装后 NSScreen 的 frame / visibleFrame 就是目标显示器（可用高度扣掉菜单栏），撤销后回到宿主机的值。
    func testScreenGeometryFollowsModelThenRestores() throws {
        let studio = try XCTUnwrap(MacDeviceModel.preset("mac-studio-m4-max"))
        XCTAssertEqual(DeviceSimulation.installDisplayOverride(for: studio, diagnostics: SPIDiagnostics()).name, "active")
        XCTAssertEqual(screen.frame, NSRect(x: 0, y: 0, width: 2560, height: 1440))
        XCTAssertEqual(screen.visibleFrame, NSRect(x: 0, y: 0, width: 2560, height: 1415))
        XCTAssertEqual(NSScreen.main?.frame.size, NSSize(width: 2560, height: 1440))

        DeviceSimulation.removeDisplayOverride()
        XCTAssertEqual(screen.frame, hostFrame)
        XCTAssertEqual(screen.visibleFrame, hostVisibleFrame)
    }

    func testLaptopScreenGeometryUsesBuiltInDisplayAndNotch() {
        _ = DeviceSimulation.installDisplayOverride(for: .macBookPro16M3Max, diagnostics: SPIDiagnostics())
        XCTAssertEqual(screen.frame, NSRect(x: 0, y: 0, width: 1728, height: 1117))
        XCTAssertEqual(screen.visibleFrame, NSRect(x: 0, y: 0, width: 1728, height: 1080), "刘海屏菜单栏 37")
        // 重新安装换成新机型的几何。
        _ = DeviceSimulation.installDisplayOverride(for: .macBookAir13M2, diagnostics: SPIDiagnostics())
        XCTAssertEqual(screen.frame, NSRect(x: 0, y: 0, width: 1470, height: 956))
        XCTAssertEqual(screen.visibleFrame, NSRect(x: 0, y: 0, width: 1470, height: 919))
    }

    /// 没给显示器几何（宽或高为 0）时不替换 frame / visibleFrame，只替换色域和 HDR。
    func testNoGeometryLeavesFrameAlone() throws {
        let result = SPIRuntimeBridge.installDisplayOverride(p3: true, hdr: false, maxHeadroom: 1, currentHeadroom: 1,
                                                            screenWidth: 0, screenHeight: 900, availHeight: 875)
        XCTAssertNoThrow(try result.get())
        XCTAssertTrue(screen.canRepresent(.p3))
        XCTAssertEqual(screen.frame, hostFrame)
        XCTAssertEqual(screen.visibleFrame, hostVisibleFrame)
        XCTAssertNil(DeviceSimulation.displayWorkAreas(for: screen))
    }

    /// 窗口布局不受模拟影响：AppKit 自己居中、约束窗口时用宿主机的真实屏幕，hostVisibleFrame 也一直是真实值。
    /// 否则在更小的宿主机屏幕上，窗口会按模拟显示器的尺寸摆到屏幕外。
    func testWindowLayoutKeepsHostScreen() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 500), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.center()
        let centered = window.frame
        let offscreen = NSRect(x: hostVisibleFrame.minX + 100, y: hostVisibleFrame.maxY + 400, width: 800, height: 500)
        let constrained = window.constrainFrameRect(offscreen, to: screen)
        XCTAssertEqual(DeviceSimulation.hostVisibleFrame, hostVisibleFrame)

        let studio = try XCTUnwrap(MacDeviceModel.preset("mac-studio-m4-max"))
        _ = DeviceSimulation.installDisplayOverride(for: studio, diagnostics: SPIDiagnostics())
        XCTAssertEqual(screen.frame.size, NSSize(width: 2560, height: 1440), "测试前提：覆盖已生效")
        window.setFrame(NSRect(origin: .zero, size: centered.size), display: false)
        window.center()
        XCTAssertEqual(window.frame, centered, "AppKit 居中按宿主机屏幕，不按 2560×1440")
        XCTAssertEqual(window.constrainFrameRect(offscreen, to: screen), constrained, "AppKit 约束窗口按宿主机可用区域")
        XCTAssertEqual(DeviceSimulation.hostVisibleFrame, hostVisibleFrame, "模拟期间 hostVisibleFrame 仍是宿主机的值")
        let areas = try XCTUnwrap(DeviceSimulation.displayWorkAreas(for: screen))
        XCTAssertEqual(areas.host, hostVisibleFrame)
        XCTAssertEqual(areas.target, CGRect(origin: .zero, size: studio.availableSize))
    }

    /// 端到端：关闭高级隐私保护时，网页的 screen / avail 就是目标显示器（WebKit 原生从 ScreenProperties 算出，不注入脚本）。
    func testPageScreenFollowsTargetDisplayWithoutAdvancedPrivacy() throws {
        _ = NSApplication.shared
        let studio = try XCTUnwrap(MacDeviceModel.preset("mac-studio-m3-ultra"))
        _ = DeviceSimulation.installDisplayOverride(for: studio, diagnostics: SPIDiagnostics())
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let webView = WKWebView(frame: window.contentView!.bounds, configuration: WKWebViewConfiguration())
        window.contentView = webView
        window.orderFront(nil)
        defer { window.close() }
        webView.loadHTMLString("<p>x</p>", baseURL: URL(string: "https://example.invalid/"))
        let done = expectation(description: "evaluated")
        var result: [Int] = []
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            webView.evaluateJavaScript("[screen.width, screen.height, screen.availWidth, screen.availHeight]") { value, _ in
                result = (value as? [NSNumber])?.map(\.intValue) ?? []
                done.fulfill()
            }
        }
        wait(for: [done], timeout: 15)
        XCTAssertEqual(result, [2560, 1440, 2560, 1415])
    }

    /// 端到端：WebKit 重新收集屏幕属性后，网页的媒体查询原生给出 P3 / HDR，不需要任何页面脚本。
    func testPageMediaQueriesFollowOverride() throws {
        _ = NSApplication.shared
        _ = DeviceSimulation.installDisplayOverride(for: .macBookPro16M3Max, diagnostics: SPIDiagnostics())
        // WebKit 监听这个通知重新收集 ScreenProperties（同一进程里之前的用例可能已经缓存过）。
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let webView = WKWebView(frame: window.contentView!.bounds, configuration: WKWebViewConfiguration())
        window.contentView = webView
        window.orderFront(nil)
        defer { window.close() }
        webView.loadHTMLString("<p>x</p>", baseURL: URL(string: "https://example.invalid/"))
        let done = expectation(description: "evaluated")
        var result: [Bool] = []
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            webView.evaluateJavaScript("[matchMedia('(color-gamut: p3)').matches, matchMedia('(dynamic-range: high)').matches]") { value, _ in
                result = (value as? [Bool]) ?? []
                done.fulfill()
            }
        }
        wait(for: [done], timeout: 15)
        XCTAssertEqual(result, [true, true])
    }
}
