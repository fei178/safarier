import XCTest
import AppKit
import SafarierCore
import SafarierNetwork
import SafarierWebKit
@testable import Safarier

@MainActor
final class StartupBrowserTabsTests: XCTestCase {
    private var session: BrowserSession!
    private var root: URL!

    override func setUp() async throws {
        _ = NSApplication.shared
        root = FileManager.default.temporaryDirectory.appendingPathComponent("startup-browser-\(UUID())")
        let profile = Profile(name: "Startup", mode: .ephemeral, spi: [])
        let factory = WebViewConfigurationFactory(credentials: InMemoryCredentialStore())
        let output = try factory.make(profile: profile, proxy: nil, processLanguages: [])
        session = BrowserSession(profile: profile, output: output, outboundDescription: "直连", diagnostics: SPIDiagnostics(), workspace: SafarierWorkspace(root: root))
    }

    override func tearDown() async throws {
        for controller in session.openControllers { controller.window.close() }
        session = nil
        try? FileManager.default.removeItem(at: root)
    }

    func testStartupCreatesOrderedTabsInOneWindowAndSelectsFirst() throws {
        // 本地页面避免依赖外部网络，同时覆盖三个标签的排序和选中状态。
        let urls = (1...3).map { URL(string: "about:blank#\($0)")! }
        session.start(urls: urls, background: true)
        let controllers = session.openControllers
        XCTAssertEqual(controllers.count, 3)
        let first = try XCTUnwrap(controllers.first)
        let windows = try XCTUnwrap(first.window.tabbedWindows)
        XCTAssertEqual(windows, controllers.map(\.window))
        XCTAssertTrue(first.window.tabGroup?.selectedWindow === first.window)
        XCTAssertEqual(controllers.map { decoded($0.webView.url) }, urls.map { decoded($0) })
    }

    func testEmptyStartupListOpensOneStartPage() throws {
        session.start(urls: [], background: true)
        XCTAssertEqual(session.openControllers.count, 1)
        XCTAssertTrue(try XCTUnwrap(session.openControllers.first).isBlankStartPage)
    }

    func testStartInfoOnlyShowsLocationForTheMeasuredExit() throws {
        let result = ProxyGeoResult(countryCode: "US", languages: ["en"], timeZoneIdentifier: "America/New_York",
                                   source: .lookup("https://example.org/"), exitIP: "192.0.2.3", locality: "Region / City")
        let info = ProfileStartInfo(profile: session.profile, number: 1, organization: .init(), proxyType: "SOCKS5", geo: result)
        let country = try XCTUnwrap(Locale.current.localizedString(forRegionCode: "US"))
        XCTAssertEqual(info.exit, .address("192.0.2.3", location: "\(country) / Region / City"))
        info.finishLookup("192.0.2.4")
        XCTAssertEqual(info.exit, .address("192.0.2.4", location: ""))
        info.finishLookup(nil)
        XCTAssertEqual(info.exit, .unavailable)
        let hint = ProxyGeoResult(countryCode: "US", languages: ["en"], timeZoneIdentifier: "America/New_York", source: .nameHint)
        XCTAssertEqual(ProfileStartInfo(profile: session.profile, number: 1, organization: .init(), proxyType: "SOCKS5", geo: hint).exit, .checking)
    }

    func testInfoIsSelectedBeforeWebTabsAndIsNotAPageOrHistoryEntry() throws {
        let info = ProfileStartInfo(profile: session.profile, number: 0, organization: .init(), proxyType: "SOCKS5", geo: nil)
        XCTAssertEqual(info.exit, .checking)
        info.finishLookup(nil)
        XCTAssertEqual(info.exit, .unavailable)
        let urls = [URL(string: "about:blank#first")!, URL(string: "about:blank#second")!]
        session.scheduleStart(urls: urls, background: true, info: info)
        session.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        let controllers = session.openControllers
        let first = try XCTUnwrap(controllers.first)
        XCTAssertTrue(first.isShowingProfileInfo)
        XCTAssertTrue(first.window.tab.accessoryView is NSImageView)
        XCTAssertFalse(first.isBlankStartPage)
        XCTAssertNil(first.webView.url)
        XCTAssertNil(first.sessionURL)
        XCTAssertTrue(first.window.tabGroup?.selectedWindow === first.window)
        XCTAssertEqual(first.window.tabbedWindows, controllers.map(\.window))
        XCTAssertEqual(controllers.dropFirst().map { decoded($0.webView.url) }, urls.map { decoded($0) })
        let ordinary = session.openTab(in: first, url: nil, background: true)
        XCTAssertFalse(ordinary.isShowingProfileInfo)
        XCTAssertTrue(ordinary.isBlankStartPage)
        XCTAssertTrue(ordinary.window.tab.accessoryView is NSImageView)
        first.displayHistory()
        XCTAssertFalse(first.isShowingProfileInfo)
        first.hideHistory()
        XCTAssertTrue(first.isShowingProfileInfo)
        first.openURL(urls[0])
        XCTAssertFalse(first.isShowingProfileInfo)
        XCTAssertNil(first.window.tab.accessoryView)
        XCTAssertTrue(session.openTabURLs.isEmpty)
    }

    func testManagerHomeAndShortcutUseTheSameDefaultAndUndoRestoresIt() throws {
        let profile = session.profile
        try session.workspace.profiles.insert(profile)
        let info = ProfileStartInfo(profile: profile, number: 0, organization: .init(), proxyType: "SOCKS5", geo: nil)
        session.start(urls: [URL(string: "about:blank")!], background: true, info: info)
        let orders = try XCTUnwrap(ProfilePlatformAccount(platform: "amazon.com").defaultTab?.url)
        XCTAssertEqual(session.homeURL, orders)
        XCTAssertEqual(session.latestStartupTabs().map(\.url), [orders])
        let custom = try XCTUnwrap(URL(string: "https://example.org/custom"))
        let result = try session.addOrReenableStartupTab(url: custom, position: .home)
        XCTAssertEqual(session.homeURL, custom)
        XCTAssertEqual(session.latestStartupTabs().map(\.url), [custom, orders])
        try session.undoStartupTabChange(result.undoToken)
        XCTAssertEqual(session.homeURL, orders)
        XCTAssertEqual(try session.workspace.profiles.record(id: profile.id), profile)
    }

    func testScheduleStartWaitsForDidFinishLaunching() throws {
        let url = URL(string: "about:blank#deferred")!
        session.scheduleStart(urls: [url], background: true)
        XCTAssertTrue(session.openControllers.isEmpty)

        session.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        XCTAssertEqual(session.openControllers.count, 1)
        XCTAssertEqual(decoded(session.openControllers.first?.webView.url), decoded(url))

        // 已经完成启动后再次调用 scheduleStart 应立即生效。
        let secondURL = URL(string: "about:blank#immediate")!
        session.scheduleStart(urls: [secondURL], background: true)
        XCTAssertEqual(session.openControllers.count, 2)
    }

    func testDockIconIsAppliedAfterApplicationFinishesLaunching() throws {
        let original = NSApp.applicationIconImage
        defer { NSApp.applicationIconImage = original }
        let icon = RunnerMain.dockIcon(NSImage(size: NSSize(width: 64, height: 64)), number: 13)
        session.dockIcon = icon
        NSApp.applicationIconImage = NSImage(size: NSSize(width: 64, height: 64))

        session.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))

        XCTAssertEqual(NSApp.applicationIconImage?.size, icon.size)
    }

    func testFirstLaunchImportsPendingCookiesIntoTheEphemeralWindowStore() async throws {
        let pending = session.workspace.pendingCookieImports
        let id = session.profile.id
        try pending.stage(PendingCookieImport(raw: "startup=first", targetDomain: "example.org"), for: id)

        session.scheduleStart(urls: [], background: true)
        session.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        let deadline = Date().addingTimeInterval(8)
        while session.openControllers.isEmpty, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let first = try XCTUnwrap(session.openControllers.first)
        let store = first.webView.configuration.websiteDataStore
        XCTAssertFalse(store.isPersistent)
        let cookies = await store.httpCookieStore.allCookies()
        XCTAssertEqual(cookies.first { $0.name == "startup" }?.value, "first")
        XCTAssertNil(try pending.load(for: id))
    }

    /// `about:blank` 的片段在不同系统上写法不同：有的系统 `URL(string:)` 自己就写成 `about:blank%231`，
    /// 有的系统是 WebKit 报回来的 `webView.url` 写成 `%23`。两边都解码后再比，只比较顺序和网址本身；
    /// 产品代码原样把 URL 交给 `webView.load`，http / https 网址的片段不受影响。
    private func decoded(_ url: URL?) -> String? {
        url.map { $0.absoluteString.removingPercentEncoding ?? $0.absoluteString }
    }
}
