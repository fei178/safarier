import XCTest
import AppKit
import Combine
import WebKit
import SafarierCore
import SafarierWebKit
@testable import Safarier

@MainActor
final class BrowserExtensionsTests: XCTestCase {
    private let record = SafarierExtensionRecord(name: "Example", version: "1.0", manifestVersion: 3, isEnabled: true)

    func testPuzzleButtonAndDevelopMenuOnlyShowExtensions() throws {
        let environment = try TestBrowserEnvironment()
        defer { environment.tearDown() }
        let session = try environment.makeSession(mode: .ephemeral)
        let controller = BrowserWindowController(session: session, webView: BrowserWebView(frame: .zero, configuration: session.configuration),
                                                 contentSize: BrowserSession.defaultContentSize)
        defer { controller.window.close() }
        let toolbar = try XCTUnwrap(controller.window.toolbar)
        let item = try XCTUnwrap(toolbar.items.first { $0.itemIdentifier.rawValue == "extensions" })
        XCTAssertNotNil(item.image)
        XCTAssertEqual(item.label, L10n.text("扩展"))
        XCTAssertTrue(item.target === controller)
        XCTAssertEqual(item.action, #selector(BrowserActions.showExtensions(_:)))
        XCTAssertTrue(controller.validateToolbarItem(item))

        let menu = BrowserMenu.make()
        let develop = try XCTUnwrap(menu.items.first { $0.title == L10n.text("开发") }?.submenu)
        let show = try XCTUnwrap(develop.items.first { $0.action == item.action })
        XCTAssertEqual(show.title, L10n.text("查看扩展…"))
        XCTAssertFalse(show.isHidden)
        XCTAssertTrue(controller.validateMenuItem(show))
        let oldImport = NSSelectorFromString("loadExtension:")
        XCTAssertFalse(menu.items.flatMap { $0.submenu?.items ?? [] }.contains { $0.action == oldImport })
        XCTAssertFalse(controller.responds(to: oldImport))
    }

    func testUpdateUnloadsRunningExtensionAndRemovesPopupAndRetry() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("Requires WKWebExtension") }
        _ = NSApplication.shared
        let environment = try TestBrowserEnvironment()
        defer { environment.tearDown() }
        let workspace = environment.workspace
        let source = environment.root.appendingPathComponent("Example", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let manifest = source.appendingPathComponent("manifest.json")
        try Data(#"{"manifest_version":3,"name":"Example","description":"Example","version":"1.0","host_permissions":["https://example.org/*"],"action":{"default_popup":"panel.html"}}"#.utf8).write(to: manifest)
        try Data("<!doctype html><title>Example 1.0</title><p>Example</p>".utf8).write(to: source.appendingPathComponent("panel.html"))
        let installed = try workspace.importExtension(from: source)
        try workspace.setExtensionEnabled(true, for: installed)
        let factory = WebViewConfigurationFactory(credentials: InMemoryCredentialStore(), safariApplicationName: nil, extensionWorkspace: workspace)
        let profile = Profile(name: "Example", mode: .ephemeral)
        let output = try factory.make(profile: profile, proxy: nil)
        let runtime = try XCTUnwrap(output.extensionRuntime as? WebExtensionRuntime)
        let session = BrowserSession(profile: profile, output: output, outboundDescription: "", diagnostics: SPIDiagnostics(), workspace: workspace)
        let tab = session.openWindow(url: nil, background: true)
        defer { tab.window.close() }
        let toolbar = try XCTUnwrap(tab.window.toolbar)
        let button = try XCTUnwrap(toolbar.items.first { $0.itemIdentifier == installed.toolbarID })
        XCTAssertEqual(button.label, installed.name)
        XCTAssertNotNil(button.image)
        XCTAssertNotNil(button.action)
        XCTAssertTrue(tab.validateToolbarItem(button))
        for host in ["example.org", "unrelated.invalid"] {
            tab.webView.loadHTMLString("<!doctype html><title>\(host)</title>", baseURL: URL(string: "https://\(host)/"))
            for _ in 0..<80 where tab.webView.title != host || tab.webView.isLoading { try await Task.sleep(for: .milliseconds(25)) }
            XCTAssertEqual(tab.webView.url?.host, host)
            XCTAssertEqual(tab.webView.title, host)
            XCTAssertTrue(toolbar.items.contains { $0 === button })
            XCTAssertTrue(tab.validateToolbarItem(button))
        }
        let model = BrowserExtensions(runtime: runtime, workspace: workspace)
        await model.waitUntilSettled()
        let startup = try XCTUnwrap(model.records.first)
        let context = try XCTUnwrap(runtime.controller.extensionContexts.first)
        XCTAssertTrue(runtime.hasPopup(for: startup.id))
        let removed = expectation(description: "旧包已从会话移除")
        let observation = model.$records.first(where: \.isEmpty).sink { _ in removed.fulfill() }
        defer { observation.cancel() }
        try Data(#"{"manifest_version":3,"name":"Example","version":"2.0"}"#.utf8).write(to: manifest)
        let updated = try workspace.installExtension(workspace.prepareExtension(from: source, replacing: startup))
        await fulfillment(of: [removed], timeout: 3)
        XCTAssertTrue(TestBrowserEnvironment.wait { !toolbar.items.contains { $0 === button } })
        XCTAssertFalse(context.isLoaded)
        XCTAssertTrue(model.records.isEmpty)
        XCTAssertTrue(model.states.isEmpty)
        XCTAssertNil(model.popup(for: startup))
        XCTAssertNil(model.popup(for: updated))
        await model.retry(startup.id)
        XCTAssertTrue(runtime.controller.extensionContexts.isEmpty)
        XCTAssertEqual(try workspace.enabledExtensions(), [updated])
    }

    func testRefreshClosesOnlyTheReplacedPackagesVisiblePopover() async throws {
        let other = SafarierExtensionRecord(name: "Other", version: "1.0", manifestVersion: 3, isEnabled: true)
        let runtime = Runtime(records: [record, other])
        let model = BrowserExtensions(runtime: runtime)
        await model.waitUntilSettled()
        runtime.supportsPopup = true
        runtime.popover = NSPopover()
        let popup = try XCTUnwrap(model.popup(for: record))
        let content = NSViewController()
        content.view = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        popup.contentViewController = content
        popup.animates = false
        let window = NSWindow(contentRect: NSRect(x: 60, y: 60, width: 400, height: 300),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        defer { popup.close(); window.close() }
        popup.show(relativeTo: .zero, of: try XCTUnwrap(window.contentView), preferredEdge: .maxY)
        runtime.records = [record]
        model.refresh()
        XCTAssertTrue(popup.isShown)
        runtime.records = []
        model.refresh()
        XCTAssertFalse(popup.isShown)
    }

    func testRetryRequiresLiveFailureInStartupSnapshot() async {
        let runtime = Runtime(records: [record])
        runtime.states[record.id] = .failed("load error")
        let model = BrowserExtensions(runtime: runtime)
        runtime.states[record.id] = .loaded
        await model.retry(record.id)
        XCTAssertEqual(model.states[record.id], .loaded, "列表打开后已恢复，不应再次加载")
        runtime.states[record.id] = .pending
        await model.retry(record.id)
        runtime.states[record.id] = nil
        await model.retry(record.id)
        XCTAssertEqual(model.status(for: record), L10n.text("未加载"))

        let other = UUID()
        runtime.states[other] = .failed("not in snapshot")
        await model.retry(other)
        XCTAssertTrue(runtime.loadRequests.isEmpty)
        XCTAssertEqual(model.records, [record])
    }

    func testFailedRetryShowsErrorUntilSuccessfulRetry() async {
        let runtime = Runtime(records: [record])
        let model = BrowserExtensions(runtime: runtime)
        runtime.loadResult = .failed("startup error")
        await model.waitUntilSettled()
        XCTAssertEqual(model.states[record.id], .failed("startup error"))
        runtime.loadResult = .failed("retry error")
        await model.retry(record.id)
        XCTAssertEqual(model.states[record.id], .failed("retry error"))
        XCTAssertTrue(model.message?.contains("retry error") == true)
        XCTAssertFalse(model.isBusy)
        runtime.loadResult = .loaded
        await model.retry(record.id)
        XCTAssertEqual(model.states[record.id], .loaded)
        XCTAssertNil(model.message)
        XCTAssertEqual(runtime.loadRequests, [record, record])
        XCTAssertTrue(runtime.popupRequests.isEmpty)
    }

    func testUnavailableRuntimeExplainsWhyInsteadOfShowingAnEmptySession() async {
        let unavailable = BrowserExtensions(runtime: nil, runtimeDetail: "runtime unavailable")
        unavailable.refresh()
        await unavailable.waitUntilSettled()
        XCTAssertTrue(unavailable.records.isEmpty)
        XCTAssertEqual(unavailable.unavailableReason, "runtime unavailable")
        XCTAssertNil(unavailable.popup(for: record))
        XCTAssertEqual(BrowserExtensions(runtime: nil).unavailableReason, L10n.text("当前环境无法运行扩展。"))
        let empty = BrowserExtensions(runtime: Runtime(records: []))
        XCTAssertTrue(empty.records.isEmpty)
        XCTAssertNil(empty.unavailableReason)
    }

    func testListWaitsForStartupWithoutOpeningPopup() async {
        let runtime = Runtime(records: [record])
        let model = BrowserExtensions(runtime: runtime)
        XCTAssertEqual(model.status(for: record), L10n.text("正在加载…"))
        await model.waitUntilSettled()
        XCTAssertEqual(model.status(for: record), L10n.text("已加载 · 无弹窗"))
        XCTAssertNil(model.popup(for: record))
        XCTAssertNotNil(model.message)
        runtime.supportsPopup = true
        XCTAssertEqual(model.status(for: record), L10n.text("已加载"))
        XCTAssertTrue(runtime.loadRequests.isEmpty)
        XCTAssertTrue(runtime.popupRequests.isEmpty)
        _ = NSApplication.shared
        let popup = NSPopover()
        runtime.popover = popup
        XCTAssertTrue(model.popup(for: record) === popup)
        XCTAssertEqual(runtime.popupRequests, [record.id])
        XCTAssertNil(model.message)
    }

    func testPopupUnavailableOrFailedAfterListOpened() async {
        let runtime = Runtime(records: [record])
        let model = BrowserExtensions(runtime: runtime)
        await model.waitUntilSettled()
        runtime.supportsPopup = true
        XCTAssertNil(model.popup(for: record))
        XCTAssertNotNil(model.message)
        XCTAssertEqual(runtime.popupRequests, [record.id])
        runtime.states[record.id] = .failed("popup error")
        XCTAssertNil(model.popup(for: record))
        XCTAssertTrue(model.message?.contains("popup error") == true)
        XCTAssertEqual(runtime.popupRequests, [record.id], "状态已变为失败，不应再次获取弹窗")
    }

    @MainActor
    private final class Runtime: WebExtensionRuntimeProtocol {
        var records: [SafarierExtensionRecord]
        var states: [UUID: WebExtensionLoadState]
        var loadResult: WebExtensionLoadState = .loaded
        var loadRequests: [SafarierExtensionRecord] = []
        var supportsPopup = false
        var popover: NSPopover?
        var popupRequests: [UUID] = []

        init(records: [SafarierExtensionRecord]) {
            self.records = records
            states = Dictionary(uniqueKeysWithValues: records.map { ($0.id, .pending) })
        }

        func refreshPackages() {}
        func waitUntilSettled() async { states = states.mapValues { $0 == .pending ? loadResult : $0 } }
        func load(_ record: SafarierExtensionRecord) async {
            loadRequests.append(record)
            states[record.id] = loadResult
        }
        func unload(_ record: SafarierExtensionRecord) { XCTFail("浏览器不应主动卸载扩展") }
        func hasPopup(for id: UUID) -> Bool { supportsPopup }
        func popup(for id: UUID) -> NSPopover? {
            popupRequests.append(id)
            return popover
        }
    }
}
