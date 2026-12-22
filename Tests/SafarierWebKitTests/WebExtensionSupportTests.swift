import XCTest
import AppKit
import Network
import WebKit
import SafarierCore
@testable import SafarierWebKit

@MainActor
private final class ExtensionNavigationObserver: NSObject, WKNavigationDelegate {
    var didFinish: (() -> Void)?

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        didFinish?()
    }
}

@MainActor
@available(macOS 15.4, *)
private final class TestWebExtensionBrowser: NSObject, WKWebExtensionControllerDelegate, WKWebExtensionWindow, WKWebExtensionTab {
    weak var page: WKWebView?
    var webViewRequests = 0
    var nativeMessages: [(String?, Any)] = []

    func webExtensionController(_ controller: WKWebExtensionController, openWindowsFor context: WKWebExtensionContext) -> [any WKWebExtensionWindow] {
        [self]
    }

    func webExtensionController(_ controller: WKWebExtensionController, focusedWindowFor context: WKWebExtensionContext) -> (any WKWebExtensionWindow)? {
        self
    }

    func webExtensionController(_ controller: WKWebExtensionController, sendMessage message: Any, toApplicationWithIdentifier applicationIdentifier: String?, for context: WKWebExtensionContext, replyHandler: @escaping (Any?, (any Error)?) -> Void) {
        nativeMessages.append((applicationIdentifier, message))
        replyHandler(["installId": "00000000-0000-4000-8000-000000000001"], nil)
    }

    func tabs(for context: WKWebExtensionContext) -> [any WKWebExtensionTab] { [self] }

    func activeTab(for context: WKWebExtensionContext) -> (any WKWebExtensionTab)? { self }

    func isPrivate(for context: WKWebExtensionContext) -> Bool { true }

    func webView(for context: WKWebExtensionContext) -> WKWebView? {
        webViewRequests += 1
        guard page?.configuration.webExtensionController === context.webExtensionController else { return nil }
        return page
    }
}

private final class TestHTTPServerState: @unchecked Sendable {
    private let lock = NSLock()
    private var storedPort: UInt16?

    func set(port: UInt16?) {
        lock.lock()
        storedPort = port
        lock.unlock()
    }

    func port() -> UInt16? {
        lock.lock()
        defer { lock.unlock() }
        return storedPort
    }
}

private final class TestHTTPServer {
    private let listener: NWListener
    let port: UInt16

    init() throws {
        let listener = try NWListener(using: .tcp, on: .any)
        self.listener = listener
        let queue = DispatchQueue(label: "WebExtensionSupportTests.http")
        let state = TestHTTPServerState()
        let started = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { newState in
            switch newState {
            case .ready:
                state.set(port: listener.port?.rawValue)
                started.signal()
            case .failed:
                started.signal()
            default:
                break
            }
        }
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, _, _ in
                let body = Data("<!doctype html><body>WebExtension test</body>".utf8)
                var response = Data("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
                response.append(body)
                connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: queue)
        guard started.wait(timeout: .now() + 5) == .success, let port = state.port() else {
            throw URLError(.cannotConnectToHost)
        }
        self.port = port
    }

    deinit { listener.cancel() }
}

@MainActor
final class WebExtensionSupportTests: XCTestCase {
    private func makeWorkspace() throws -> SafarierWorkspace {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("webextension-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return SafarierWorkspace(root: root)
    }

    private func popupSource(in workspace: SafarierWorkspace, name: String, version: String) throws -> URL {
        let source = workspace.root.appendingPathComponent("\(name)-\(version)", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let manifest = #"{"manifest_version":3,"name":"\#(name)","description":"Local popup","version":"\#(version)","action":{"default_popup":"panel.html"}}"#
        try Data(manifest.utf8).write(to: source.appendingPathComponent("manifest.json"))
        try Data("<!doctype html><p>Example</p>".utf8).write(to: source.appendingPathComponent("panel.html"))
        return source
    }

    private func importPopup(in workspace: SafarierWorkspace, name: String = "Example") throws -> SafarierExtensionRecord {
        try workspace.importExtension(from: popupSource(in: workspace, name: name, version: "1.0"))
    }

    @available(macOS 15.4, *)
    private func makeRuntime(in workspace: SafarierWorkspace, profile: Profile = Profile(name: "test", mode: .ephemeral)) throws -> WebExtensionRuntime {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let mount = WebExtensionSupport.attach(profile: profile, workspace: workspace, to: configuration)
        return try XCTUnwrap(mount.runtime as? WebExtensionRuntime)
    }

    func testFactoryKeepsNativePopupOnProfileProxyAndOffOrdinaryPages() async throws {
        let workspace = try makeWorkspace()
        let proxy = ProxySettings(name: "example", kind: .socks5, host: "192.0.2.1", port: 1080)
        let profile = Profile(name: "extensions", mode: .ephemeral, proxyID: proxy.id)
        let record = try importPopup(in: workspace)
        try workspace.setExtensionEnabled(true, for: record)
        let factory = WebViewConfigurationFactory(credentials: InMemoryCredentialStore(), safariApplicationName: "Example", extensionWorkspace: workspace)
        XCTAssertThrowsError(try factory.make(profile: profile, proxy: nil))
        let output = try factory.make(profile: profile, proxy: proxy)
        guard #available(macOS 15.4, *) else {
            XCTAssertNil(output.extensionRuntime)
            XCTAssertEqual(output.report[.webExtensions].name, "unavailable")
            return
        }
        let runtime = try XCTUnwrap(output.extensionRuntime)
        let controller = try XCTUnwrap((runtime as? WebExtensionRuntime)?.controller)
        let settings = controller.configuration
        let store = output.configuration.websiteDataStore
        XCTAssertFalse(settings.isPersistent)
        XCTAssertTrue(settings.defaultWebsiteDataStore === store)
        XCTAssertTrue(settings.webViewConfiguration.websiteDataStore === store)
        XCTAssertEqual(settings.webViewConfiguration.applicationNameForUserAgent, "Example")
        XCTAssertTrue(output.configuration.webExtensionController === controller)
        XCTAssertTrue(settings.webViewConfiguration.userContentController === output.configuration.userContentController)
        XCTAssertTrue(output.configuration.userContentController.userScripts.isEmpty)
        XCTAssertEqual(output.report[.webExtensions].name, "unverified")
        XCTAssertEqual(runtime.records.map(\.id), [record.id])
        XCTAssertEqual(runtime.states[record.id], .pending)
        XCTAssertFalse(runtime.hasPopup(for: record.id))

        // 启动任务尚未执行，手动加载应等待同一个任务而非再建一份上下文。
        await runtime.load(record)
        XCTAssertEqual(runtime.states[record.id], .loaded)
        await runtime.waitUntilSettled()
        XCTAssertEqual(controller.extensionContexts.count, 1)
        let context = try XCTUnwrap(controller.extensionContexts.first)
        XCTAssertEqual(context.uniqueIdentifier, record.id.uuidString)
        XCTAssertTrue(context.currentPermissions.isEmpty)
        XCTAssertTrue(context.currentPermissionMatchPatterns.isEmpty)
        XCTAssertTrue(context.hasAccessToPrivateData)
        XCTAssertTrue(context.openTabs.isEmpty)
        XCTAssertTrue(context.webViewConfiguration?.websiteDataStore === store)
        XCTAssertTrue(runtime.hasPopup(for: record.id))
        let popup = try XCTUnwrap(runtime.popup(for: record.id))
        let action = try XCTUnwrap(context.action(for: nil))
        XCTAssertTrue(popup === action.popupPopover)
        XCTAssertFalse(popup.isShown)
        let popupStore = try XCTUnwrap(action.popupWebView?.configuration.websiteDataStore)
        XCTAssertTrue(popupStore === store)
        XCTAssertEqual(popupStore.proxyConfigurations.count, 1)
        XCTAssertEqual(popupStore.proxyConfigurations.first?.allowFailover, false)
        runtime.unload(record)
        XCTAssertNil(runtime.states[record.id])
        XCTAssertFalse(context.isLoaded)
        XCTAssertTrue(controller.extensionContexts.isEmpty)
        XCTAssertFalse(runtime.hasPopup(for: record.id))
        XCTAssertNil(runtime.popup(for: record.id))
    }

    func testNativeMessagingPermissionIsGrantedWhenRequested() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("Requires WKWebExtension") }
        let workspace = try makeWorkspace()
        let source = try popupSource(in: workspace, name: "Native messaging", version: "1.0")
        let manifestURL = source.appendingPathComponent("manifest.json")
        var manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any])
        manifest["permissions"] = ["nativeMessaging"]
        try JSONSerialization.data(withJSONObject: manifest).write(to: manifestURL)

        let record = try workspace.importExtension(from: source)
        try workspace.setExtensionEnabled(true, for: record)
        let runtime = try makeRuntime(in: workspace)
        await runtime.load(record)
        let context = try XCTUnwrap(runtime.controller.extensionContexts.first)
        XCTAssertTrue(context.currentPermissions.contains(.nativeMessaging))
        runtime.unload(record)
    }

    func testNativeMessagingPromiseAPIReachesControllerDelegate() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("Requires WKWebExtension") }
        guard let sourcePath = ProcessInfo.processInfo.environment["PASSKEY_SIM_EXTENSION_DIR"] else {
            throw XCTSkip("Set PASSKEY_SIM_EXTENSION_DIR to the Passkey Simulator extension source")
        }
        let workspace = try makeWorkspace()
        let source = URL(fileURLWithPath: sourcePath, isDirectory: true)
        let record = try workspace.importExtension(from: source)
        try workspace.setExtensionEnabled(true, for: record)

        let runtime = try makeRuntime(in: workspace)
        let browser = TestWebExtensionBrowser()
        runtime.controller.delegate = browser
        await runtime.load(record)
        guard let context = runtime.controller.extensionContexts.first else {
            XCTFail("Native messaging extension did not load: \(String(describing: runtime.states[record.id]))")
            return
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            context.loadBackgroundContent { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            }
        }
        for _ in 0..<100 where browser.nativeMessages.isEmpty {
            try await Task.sleep(for: .milliseconds(50))
        }
        let call = try XCTUnwrap(browser.nativeMessages.first)
        XCTAssertEqual(call.0, "com.passkeysimulator.install_id")
        XCTAssertEqual((call.1 as? [String: Any])?["type"] as? String, "getInstallId")
        runtime.unload(record)
    }

    func testGlobalEnablementKeepsContextsAndStoresSeparateAcrossProfiles() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("Requires WKWebExtension") }
        let workspace = try makeWorkspace()
        let record = try importPopup(in: workspace)
        try workspace.setExtensionEnabled(true, for: record)
        let proxy = ProxySettings(name: "example", kind: .socks5, host: "192.0.2.1", port: 1080)
        let factory = WebViewConfigurationFactory(credentials: InMemoryCredentialStore(), safariApplicationName: nil, extensionWorkspace: workspace)
        let proxied = try factory.make(profile: Profile(name: "proxy", mode: .ephemeral, proxyID: proxy.id), proxy: proxy)
        let direct = try factory.make(profile: Profile(name: "direct", mode: .ephemeral), proxy: nil)
        let first = try XCTUnwrap(proxied.extensionRuntime as? WebExtensionRuntime)
        let second = try XCTUnwrap(direct.extensionRuntime as? WebExtensionRuntime)
        defer { first.unload(record); second.unload(record) }
        await first.waitUntilSettled()
        await second.waitUntilSettled()
        XCTAssertEqual(first.records, second.records)
        XCTAssertEqual(first.states, [record.id: .loaded])
        XCTAssertEqual(second.states, [record.id: .loaded])
        XCTAssertFalse(first.controller === second.controller)
        let firstContext = try XCTUnwrap(first.controller.extensionContexts.first)
        let secondContext = try XCTUnwrap(second.controller.extensionContexts.first)
        XCTAssertFalse(firstContext === secondContext)
        XCTAssertEqual(firstContext.uniqueIdentifier, record.id.uuidString)
        XCTAssertEqual(secondContext.uniqueIdentifier, record.id.uuidString)
        let firstStore = try XCTUnwrap(firstContext.webViewConfiguration?.websiteDataStore)
        let secondStore = try XCTUnwrap(secondContext.webViewConfiguration?.websiteDataStore)
        XCTAssertFalse(firstStore === secondStore)
        XCTAssertTrue(firstStore === proxied.configuration.websiteDataStore)
        XCTAssertTrue(secondStore === direct.configuration.websiteDataStore)
        XCTAssertEqual(firstStore.proxyConfigurations.first?.allowFailover, false)
        XCTAssertTrue(secondStore.proxyConfigurations.isEmpty)
    }

    func testGlobalDisableKeepsOrderedStartupSnapshotButNextRuntimeLoadsNothing() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("Requires WKWebExtension") }
        let workspace = try makeWorkspace()
        let first = try importPopup(in: workspace, name: "Zulu")
        let second = try importPopup(in: workspace, name: "Alpha")
        try workspace.setExtensionEnabled(true, for: first)
        try workspace.setExtensionEnabled(true, for: second)
        let snapshot = try workspace.enabledExtensions()
        let runtime = try makeRuntime(in: workspace)
        defer { for record in snapshot { runtime.unload(record) } }
        XCTAssertEqual(runtime.records, snapshot)
        await runtime.waitUntilSettled()
        let contexts = runtime.controller.extensionContexts
        XCTAssertEqual(contexts.count, 2)

        for record in snapshot { try workspace.setExtensionEnabled(false, for: record) }
        let next = try makeRuntime(in: workspace)
        await next.waitUntilSettled()
        XCTAssertTrue(next.records.isEmpty)
        XCTAssertTrue(next.states.isEmpty)
        XCTAssertTrue(next.controller.extensionContexts.isEmpty)
        XCTAssertEqual(runtime.records, snapshot)
        XCTAssertTrue(runtime.records.allSatisfy(\.isEnabled))
        XCTAssertEqual(runtime.states, [first.id: .loaded, second.id: .loaded])
        XCTAssertEqual(runtime.controller.extensionContexts, contexts)
    }

    func testLaterInstallIsIdempotentAndCanBeReenabled() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("Requires WKWebExtension") }
        let workspace = try makeWorkspace()
        let profile = Profile(name: "empty", mode: .ephemeral)
        let factory = WebViewConfigurationFactory(credentials: InMemoryCredentialStore(), safariApplicationName: nil, extensionWorkspace: workspace)
        let output = try factory.make(profile: profile, proxy: nil)
        let runtime = try XCTUnwrap(output.extensionRuntime as? WebExtensionRuntime)
        XCTAssertEqual(output.report[.webExtensions], .notRequested)
        let record = try importPopup(in: workspace)
        await runtime.load(record)
        let context = try XCTUnwrap(runtime.controller.extensionContexts.first)
        await runtime.load(record)
        XCTAssertEqual(runtime.controller.extensionContexts, [context])
        XCTAssertTrue(runtime.records.isEmpty)
        runtime.unload(record)
        await runtime.load(record)
        XCTAssertEqual(runtime.states[record.id], .loaded)
        XCTAssertEqual(runtime.controller.extensionContexts.count, 1)
        XCTAssertFalse(context.isLoaded)
        runtime.unload(record)
    }

    func testPopupGetsSupportedDeclaredPermissionsAndSiteAccess() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("Requires WKWebExtension") }
        let workspace = try makeWorkspace()
        let record = try importPopup(in: workspace)
        let manifest = workspace.extensionResourceURL(for: record).appendingPathComponent("manifest.json")
        let json = #"{"manifest_version":3,"name":"Example","description":"Local settings","version":"1.0","permissions":["storage","cookies","scripting","tabs"],"host_permissions":["https://example.com/*"],"action":{"default_popup":"panel.html"}}"#
        try Data(json.utf8).write(to: manifest)
        let runtime = try makeRuntime(in: workspace)
        await runtime.load(record)
        defer { runtime.unload(record) }
        let context = try XCTUnwrap(runtime.controller.extensionContexts.first)
        XCTAssertEqual(context.currentPermissions, [.storage, .cookies, .scripting, .tabs])
        let pattern = try XCTUnwrap(context.currentPermissionMatchPatterns.first)
        XCTAssertEqual(pattern.string, "https://example.com/*")
        XCTAssertTrue(context.openTabs.isEmpty)
        XCTAssertTrue(context.hasAccessToPrivateData)
        XCTAssertTrue(runtime.hasPopup(for: record.id))
    }

    func testEnabledExtensionInjectsOnlyIntoMatchingWebKitPages() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("Requires WKWebExtension") }
        let workspace = try makeWorkspace()
        let profile = Profile(name: "injection", mode: .ephemeral)
        let record = try importPopup(in: workspace)
        let directory = workspace.extensionResourceURL(for: record)
        let manifest = #"{"manifest_version":3,"name":"Example","description":"Content script test","version":"1.0","permissions":["storage","cookies"],"host_permissions":["http://127.0.0.1/*"],"content_scripts":[{"matches":["http://127.0.0.1/*"],"js":["inject.js"],"run_at":"document_start","world":"MAIN"}]}"#
        try Data(manifest.utf8).write(to: directory.appendingPathComponent("manifest.json"))
        try Data("window.__safarierExtensionInjected = true; document.addEventListener('DOMContentLoaded', () => document.documentElement.setAttribute('data-safarier-extension-injected', 'true'), { once: true });".utf8).write(to: directory.appendingPathComponent("inject.js"))
        try workspace.setExtensionEnabled(true, for: record)

        let factory = WebViewConfigurationFactory(credentials: InMemoryCredentialStore(), safariApplicationName: nil, extensionWorkspace: workspace)
        let output = try factory.make(profile: profile, proxy: nil)
        let runtime = try XCTUnwrap(output.extensionRuntime as? WebExtensionRuntime)
        let server = try TestHTTPServer()
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 640, height: 480), configuration: output.configuration)
        let browser = TestWebExtensionBrowser()
        browser.page = view
        runtime.controller.delegate = browser
        let window = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 640, height: 480), styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.makeKeyAndOrderFront(nil)
        let observer = ExtensionNavigationObserver()
        view.navigationDelegate = observer
        await runtime.waitUntilSettled()
        XCTAssertEqual(runtime.states[record.id], .loaded)
        let context = try XCTUnwrap(runtime.controller.extensionContexts.first)
        XCTAssertTrue(context.hasInjectedContent)
        XCTAssertTrue(context.currentPermissionMatchPatterns.contains { $0.string == "http://127.0.0.1/*" })
        XCTAssertTrue(context.hasAccess(to: URL(string: "http://127.0.0.1:\(server.port)/test")!))
        XCTAssertTrue(context.openTabs.contains(AnyHashable(browser)))
        XCTAssertTrue(browser.webView(for: context) === view)
        runtime.controller.didOpenWindow(browser)
        runtime.controller.didOpenTab(browser)
        runtime.controller.didActivateTab(browser)
        defer {
            view.stopLoading()
            view.navigationDelegate = nil
            window.contentView = nil
            window.close()
            runtime.unload(record)
        }

        var loaded = expectation(description: "matching site loaded")
        observer.didFinish = { loaded.fulfill() }
        view.load(URLRequest(url: URL(string: "http://127.0.0.1:\(server.port)/test")!))
        await fulfillment(of: [loaded], timeout: 10)
        try await Task.sleep(for: .milliseconds(100))
        let matchedSiteInjected = try await view.evaluateJavaScript("window.__safarierExtensionInjected === true") as? Bool
        let pageURL = try XCTUnwrap(view.url)
        let domInjected = try await view.evaluateJavaScript("document.documentElement.dataset.safarierExtensionInjected === 'true'") as? Bool
        XCTAssertEqual(domInjected, true, "url=\(pageURL); tabs=\(context.openTabs.count); content=\(context.hasInjectedContent(for: pageURL)); tabAccess=\(context.hasAccess(to: pageURL, in: browser)); status=\(context.permissionStatus(for: pageURL, in: browser)); webViews=\(browser.webViewRequests); errors=\(context.errors)")
        XCTAssertEqual(matchedSiteInjected, true)

        loaded = expectation(description: "unmatched site loaded")
        observer.didFinish = { loaded.fulfill() }
        view.load(URLRequest(url: URL(string: "http://localhost:\(server.port)/test")!))
        await fulfillment(of: [loaded], timeout: 10)
        let unmatchedSiteInjected = try await view.evaluateJavaScript("window.__safarierExtensionInjected === true") as? Bool
        XCTAssertEqual(unmatchedSiteInjected, false)
    }

    func testUnloadCancelsPendingStartupAndDoesNotResurrectIt() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("Requires WKWebExtension") }
        let workspace = try makeWorkspace()
        let profile = Profile(name: "pending", mode: .ephemeral)
        let record = try importPopup(in: workspace)
        let other = try makeRuntime(in: workspace)
        try workspace.setExtensionEnabled(true, for: record)
        let runtime = try makeRuntime(in: workspace, profile: profile)
        XCTAssertTrue(other.records.isEmpty)
        XCTAssertNil(other.states[record.id])
        XCTAssertEqual(runtime.states[record.id], .pending)
        runtime.unload(record)
        await runtime.waitUntilSettled()
        XCTAssertEqual(runtime.records.map(\.id), [record.id])
        XCTAssertNil(runtime.states[record.id])
        await runtime.load(record)
        XCTAssertEqual(runtime.controller.extensionContexts.count, 1)
        XCTAssertEqual(runtime.states[record.id], .loaded)
        runtime.unload(record)
    }

    func testWebKitManifestErrorFailsWithoutLoadingAndCanBeRetried() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("Requires WKWebExtension") }
        let workspace = try makeWorkspace()
        let record = try importPopup(in: workspace)
        let manifest = workspace.extensionResourceURL(for: record).appendingPathComponent("manifest.json")
        let original = try Data(contentsOf: manifest)
        // WebKit 可以返回有清单错误的扩展对象，而不是抛出异常。
        try Data(#"{"manifest_version":3,"name":"Example","action":{"default_popup":"panel.html"}}"#.utf8).write(to: manifest)
        let runtime = try makeRuntime(in: workspace)
        await runtime.load(record)
        guard case .failed = runtime.states[record.id] else { return XCTFail("Invalid manifest marked loaded") }
        XCTAssertTrue(runtime.controller.extensionContexts.isEmpty)
        XCTAssertNil(runtime.popup(for: record.id))
        try original.write(to: manifest)
        await runtime.load(record)
        XCTAssertEqual(runtime.states[record.id], .loaded)
        runtime.unload(record)
    }

    func testRetryCannotReloadReplacedPackageAndRestartKeepsContextIdentifier() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("Requires WKWebExtension") }
        let workspace = try makeWorkspace()
        let record = try importPopup(in: workspace)
        try workspace.setExtensionEnabled(true, for: record)
        let profile = Profile(name: "original", mode: .ephemeral)
        let lock = try ProfileLock.acquire(profileID: profile.id, in: workspace.locksDirectory)
        defer { lock.release() }
        // 工作区保留启用记录，但 WebKit 首次解析包时资源不可用。
        let manifest = workspace.extensionResourceURL(for: record).appendingPathComponent("manifest.json")
        let contents = try Data(contentsOf: manifest)
        try FileManager.default.removeItem(at: manifest)
        let runtime = try makeRuntime(in: workspace, profile: profile)
        defer { runtime.unload(record) }
        let original = try XCTUnwrap(runtime.records.first)
        await runtime.waitUntilSettled()
        guard case .failed = runtime.states[record.id] else { return XCTFail("Missing manifest marked loaded") }
        try contents.write(to: manifest)

        let source = try popupSource(in: workspace, name: record.name, version: "2.0")
        let package = try workspace.prepareExtension(from: source, replacing: original)
        let updated = try workspace.installExtension(package)
        XCTAssertEqual(updated.id, original.id)
        XCTAssertNotEqual(updated.packageID, original.packageID)
        await runtime.load(original)
        XCTAssertTrue(runtime.records.isEmpty)
        XCTAssertTrue(runtime.states.isEmpty)
        XCTAssertTrue(runtime.controller.extensionContexts.isEmpty)
        XCTAssertNil(runtime.popup(for: record.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: manifest.path))

        let next = try makeRuntime(in: workspace)
        defer { next.unload(updated) }
        await next.waitUntilSettled()
        XCTAssertEqual(next.records, [updated])
        XCTAssertEqual(next.states, [record.id: .loaded])
        let updatedContext = try XCTUnwrap(next.controller.extensionContexts.first)
        XCTAssertEqual(updatedContext.uniqueIdentifier, record.id.uuidString)
        XCTAssertEqual(updatedContext.webExtension.version, "2.0")
    }

    func testRefreshCancelsOnlyReplacedPackageWhileStartupIsPending() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("Requires WKWebExtension") }
        let workspace = try makeWorkspace()
        let first = try importPopup(in: workspace)
        let other = try importPopup(in: workspace, name: "Other")
        try workspace.setExtensionEnabled(true, for: first)
        try workspace.setExtensionEnabled(true, for: other)
        let runtime = try makeRuntime(in: workspace)
        defer { runtime.unload(other) }
        let source = try popupSource(in: workspace, name: first.name, version: "2.0")
        try workspace.installExtension(workspace.prepareExtension(from: source, replacing: first))
        try runtime.refreshPackages()
        await runtime.waitUntilSettled()
        XCTAssertEqual(runtime.records.map(\.id), [other.id])
        XCTAssertEqual(runtime.states, [other.id: .loaded])
        XCTAssertEqual(runtime.controller.extensionContexts.map(\.uniqueIdentifier), [other.id.uuidString])
        XCTAssertNil(runtime.popup(for: first.id))
    }

    func testPopupResourceErrorsAreReportedOnlyAfterOpening() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("Requires WKWebExtension") }
        let workspace = try makeWorkspace()
        let record = try importPopup(in: workspace)
        let runtime = try makeRuntime(in: workspace)
        await runtime.load(record)
        let context = try XCTUnwrap(runtime.controller.extensionContexts.first)
        XCTAssertTrue(runtime.hasPopup(for: record.id))
        let panel = workspace.extensionResourceURL(for: record).appendingPathComponent("panel.html")
        try FileManager.default.removeItem(at: panel)
        let failed = expectation(forNotification: WKWebExtensionContext.errorsDidUpdateNotification, object: context)
        XCTAssertNotNil(runtime.popup(for: record.id))
        await fulfillment(of: [failed], timeout: 5)
        guard case .failed = runtime.states[record.id] else { return XCTFail("Missing popup marked loaded") }
        XCTAssertFalse(runtime.hasPopup(for: record.id))
        runtime.unload(record)
        XCTAssertNil(runtime.states[record.id])
    }

    func testAttachRefusesWrongStoreMissingProxyOrFailover() throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("Requires WKWebExtension") }
        let workspace = try makeWorkspace()
        let proxy = ProxySettings(name: "example", kind: .socks5, host: "192.0.2.1", port: 1080)
        let profile = Profile(name: "isolated", mode: .ephemeral, proxyID: proxy.id)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let noProxy = WebExtensionSupport.attach(profile: profile, workspace: workspace, to: configuration)
        XCTAssertNil(noProxy.runtime)
        XCTAssertEqual(noProxy.state.name, "degraded")
        let persistent = Profile(name: "other", mode: .persistent)
        let wrongStore = WebExtensionSupport.attach(profile: persistent, workspace: workspace, to: configuration)
        XCTAssertNil(wrongStore.runtime)
        XCTAssertEqual(wrongStore.state.name, "degraded")
        var unsafeProxy = try ProxyConfigurationBuilder.makeConfiguration(for: proxy, password: nil)
        unsafeProxy.allowFailover = true
        configuration.websiteDataStore.proxyConfigurations = [unsafeProxy]
        let failover = WebExtensionSupport.attach(profile: profile, workspace: workspace, to: configuration)
        XCTAssertNil(failover.runtime)
        XCTAssertEqual(failover.state.name, "degraded")
    }
}
