import XCTest
import Network
import WebKit
import SafarierCore
@testable import SafarierWebKit

@MainActor
private final class PasskeyTestNavigation: NSObject, WKNavigationDelegate {
    var didFinish: (() -> Void)?

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        didFinish?()
    }
}

private final class PasskeyTestServerState: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt16?

    func set(_ value: UInt16?) { lock.lock(); self.value = value; lock.unlock() }
    func get() -> UInt16? { lock.lock(); defer { lock.unlock() }; return value }
}

private final class PasskeyTestServer {
    private let listener: NWListener
    let port: UInt16

    init() throws {
        let listener = try NWListener(using: .tcp, on: .any)
        self.listener = listener
        let queue = DispatchQueue(label: "PasskeySimulatorIntegrationTests.http")
        let state = PasskeyTestServerState()
        let started = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { newState in
            switch newState {
            case .ready:
                state.set(listener.port?.rawValue)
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
                let body = Data("<!doctype html><title>Passkey test</title><body>Local WebAuthn test</body>".utf8)
                var response = Data("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
                response.append(body)
                connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: queue)
        guard started.wait(timeout: .now() + 5) == .success, let port = state.get() else {
            throw URLError(.cannotConnectToHost)
        }
        self.port = port
    }

    deinit { listener.cancel() }
}

@MainActor
@available(macOS 15.4, *)
private final class PasskeyTestBrowser: NSObject, WKWebExtensionControllerDelegate, WKWebExtensionWindow, WKWebExtensionTab {
    weak var page: WKWebView?

    func webExtensionController(_ controller: WKWebExtensionController, openWindowsFor context: WKWebExtensionContext) -> [any WKWebExtensionWindow] { [self] }
    func webExtensionController(_ controller: WKWebExtensionController, focusedWindowFor context: WKWebExtensionContext) -> (any WKWebExtensionWindow)? { self }
    func tabs(for context: WKWebExtensionContext) -> [any WKWebExtensionTab] { [self] }
    func activeTab(for context: WKWebExtensionContext) -> (any WKWebExtensionTab)? { self }
    func isPrivate(for context: WKWebExtensionContext) -> Bool { true }
    func webView(for context: WKWebExtensionContext) -> WKWebView? {
        guard page?.configuration.webExtensionController === context.webExtensionController else { return nil }
        return page
    }
}

@MainActor
final class PasskeySimulatorIntegrationTests: XCTestCase {
    func testPasskeySimulatorRunsCreateAndGetInsideNativeWebKit() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("Requires WKWebExtension") }
        guard let sourcePath = ProcessInfo.processInfo.environment["PASSKEY_SIM_EXTENSION_DIR"] else {
            throw XCTSkip("Set PASSKEY_SIM_EXTENSION_DIR to the extension source directory")
        }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pksim-webkit-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SafarierWorkspace(root: root)
        let source = URL(fileURLWithPath: sourcePath, isDirectory: true)
        let record = try workspace.importExtension(from: source)
        let profile = Profile(name: "Passkey WebKit test", mode: .ephemeral)
        try workspace.setExtensionEnabled(true, for: record)

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let mount = WebExtensionSupport.attach(profile: profile, workspace: workspace, to: configuration)
        let runtime = try XCTUnwrap(mount.runtime as? WebExtensionRuntime)
        let browser = PasskeyTestBrowser()
        runtime.controller.delegate = browser
        let webView = WKWebView(frame: .zero, configuration: configuration)
        browser.page = webView
        runtime.didOpenWindow(browser)
        runtime.didOpenTab(browser)
        runtime.didActivateTab(browser, previousActiveTab: nil)
        await runtime.load(record)
        await runtime.waitUntilSettled()
        XCTAssertEqual(runtime.states[record.id], .loaded)

        let server = try PasskeyTestServer()
        let navigation = PasskeyTestNavigation()
        webView.navigationDelegate = navigation
        let loaded = expectation(description: "local WebKit page loaded")
        navigation.didFinish = { loaded.fulfill() }
        webView.load(URLRequest(url: URL(string: "http://localhost:\(server.port)/")!))
        await fulfillment(of: [loaded], timeout: 10)

        var enabled = false
        for _ in 0..<50 {
            enabled = (try await webView.evaluateJavaScript("window.__pksim?.isEnabled() === true") as? Bool) ?? false
            if enabled { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let state = try await webView.evaluateJavaScript("({has: typeof window.__pksim, installed: window.__pksimInstalled, enabled: window.__pksim?.isEnabled(), create: String(navigator.credentials.create).slice(0, 100)})")
        XCTAssertTrue(enabled, "The MAIN-world content script or extension message bridge did not become ready; state=\(String(describing: state))")

        let script = """
        window.__pksimTestResult = { state: 'running' };
        (async () => {
          try {
            const created = await navigator.credentials.create({ publicKey: {
              challenge: new Uint8Array([1, 2, 3]),
              rp: { id: 'localhost', name: 'Local test' },
              user: { id: new Uint8Array([4, 5, 6]), name: 'test-user', displayName: 'Test User' },
              pubKeyCredParams: [{ type: 'public-key', alg: -7 }]
            }});
            const asserted = await navigator.credentials.get({ publicKey: {
              challenge: new Uint8Array([7, 8, 9]),
              rpId: 'localhost',
              allowCredentials: [{ type: 'public-key', id: created.rawId }]
            }});
            window.__pksimTestResult = {
              state: 'done', createdId: created.id, assertedId: asserted.id,
              clientDataType: JSON.parse(new TextDecoder().decode(asserted.response.clientDataJSON)).type,
              signatureLength: asserted.response.signature.byteLength
            };
            window.__pksim.list().then(value => { window.__pksimTestList = value; });
          } catch (error) {
            window.__pksimTestResult = { state: 'error', name: error.name, message: error.message };
          }
        })();
        """
        _ = try await webView.evaluateJavaScript(script)
        var result: [String: Any]?
        for _ in 0..<80 {
            result = try await webView.evaluateJavaScript("window.__pksimTestResult") as? [String: Any]
            if let result, result["state"] as? String != "running" { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let completed = try XCTUnwrap(result)
        XCTAssertEqual(completed["state"] as? String, "done", "WebKit flow failed: \(completed)")
        XCTAssertEqual(completed["createdId"] as? String, completed["assertedId"] as? String)
        XCTAssertEqual(completed["clientDataType"] as? String, "webauthn.get")
        XCTAssertGreaterThan(completed["signatureLength"] as? Int ?? 0, 0)

        var list: [String: Any]?
        for _ in 0..<30 {
            list = try await webView.evaluateJavaScript("window.__pksimTestList") as? [String: Any]
            if list != nil { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let items = try XCTUnwrap(list?["items"] as? [[String: Any]])
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?["rpId"] as? String, "localhost")

        runtime.unload(record)
    }
}
