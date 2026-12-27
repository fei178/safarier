import AppKit
import Foundation
import WebKit
import SafarierCore
import SafarierWebKit

/// 一个 Runner 进程 = 一个环境的浏览会话。所有窗口和标签共用同一个 WKWebViewConfiguration：
/// 同一个网站数据存储、同一个代理（或 sing-box）、同样的原生引擎接口设置和机型模拟。
@MainActor
final class BrowserSession: NSObject, NSApplicationDelegate, BrowserActions {
    static let defaultContentSize = NSSize(width: 1280, height: 800)

    private(set) var profile: Profile
    private var startupTabsKey: WritableKeyPath<Profile, [StartupTab]> = \.startupTabs
    var homeURL: URL? { profile[keyPath: startupTabsKey].first(where: \.isEnabled)?.url }
    let workspace: SafarierWorkspace
    let loginCredentials: any CredentialStore
    private weak var startInfo: ProfileStartInfo?
    let outboundDescription: String
    let configuration: WKWebViewConfiguration
    let extensionRuntime: (any WebExtensionRuntimeProtocol)?
    let device: MacDeviceModel?
    let isPrivate: Bool
    let accent: NSColor
    let startPageDetails: [String]
    let downloads = DownloadsController()
    let report: PrivacyCapabilityReport
    /// 网页打开的弹窗建 WebView 前补齐页面级隐私设置（本会话实际生效的那一套，见 `WebViewConfigurationFactory.Output.preparePopup`）。
    private let preparePopup: @MainActor (WKWebViewConfiguration) -> PrivacyCapabilityReport
    /// 4 参数导航决策回调放行前，在单次导航的 WKWebpagePreferences 上确保高级隐私保护位（同一个隐私适配器）。
    private let prepareNavigationPreferences: @MainActor (WKWebpagePreferences) -> Void
    /// 最近一个弹窗配置上的落实情况（测试和诊断用）。
    private(set) var lastPopupReport: PrivacyCapabilityReport?
    private let deviceSimulation: DeviceSimulation?
    private var controllers: [BrowserWindowController] = []
    private var extensionWindows: [BrowserExtensionWindow] = []
    private weak var activeExtensionTab: BrowserWindowController?
    private var sourceWindows: [PageSourceWindowController] = []
    private var lastLoggedDeviceState: CapabilityState?
    var dockIcon: NSImage?
    private var didFinishLaunching = false
    private var pendingStartup: (urls: [URL], background: Bool, info: ProfileStartInfo?)?
    /// 默认关闭：普通浏览时不向系统登记可远程检查的调试目标。「开发 → 允许检查网页元素」打开，
    /// ⌥⌘I / ⌥⌘C 打开检查器时也会自动打开（之后新开的窗口、网页弹窗都跟着这个值）。网页读不到它。
    private(set) var inspectable = false
    /// 最近关闭的标签的网址（最新的在最后），⇧⌘T 依次恢复。
    private(set) var closedTabURLs: [URL] = []
    static let closedTabLimit = 20
    /// 本环境的浏览历史：持久环境落盘（history/<PROFILE_ID>.json），临时环境只在内存里。
    let history: BrowsingHistoryStore
    /// 「关闭窗口前询问」等浏览器偏好（测试换成独立的 suite）。
    let preferences: UserDefaults
    static let confirmBeforeCloseKey = "SafarierConfirmBeforeClosingWindows"
    /// ⌘Q 确认后回复 AppKit（测试换掉它，不真的退出测试进程）。
    var replyToTermination: (Bool) -> Void = { NSApp.reply(toApplicationShouldTerminate: $0) }
    /// 写入或撤销启动页签后广播跨进程同步通知（测试可注入拦截）。
    var onProfilesDidChange: (String) -> Void = { scope in
        ProfilesSyncNotification.post(scope: scope)
    }

    /// 和管理器里环境头像一样的配色（按 id 固定），方便认出窗口属于哪个环境。
    private static let palette: [NSColor] = [.systemBlue, .systemPurple, .systemPink, .systemOrange, .systemTeal, .systemGreen, .systemIndigo, .systemMint, .systemBrown]

    init(
        profile: Profile,
        output: WebViewConfigurationFactory.Output,
        outboundDescription: String,
        diagnostics: SPIDiagnostics,
        workspace: SafarierWorkspace? = nil,
        history: BrowsingHistoryStore? = nil,
        preferences: UserDefaults = .standard,
        loginCredentials: (any CredentialStore)? = nil
    ) {
        self.profile = profile
        let workspace = workspace ?? (try! SafarierWorkspace.default())
        self.workspace = workspace
        self.loginCredentials = loginCredentials ?? workspace.credentialStore
        self.history = history ?? BrowsingHistoryStore.store(for: profile, in: workspace)
        self.preferences = preferences
        self.outboundDescription = outboundDescription
        self.configuration = output.configuration
        self.extensionRuntime = output.extensionRuntime
        self.report = output.report
        self.preparePopup = output.preparePopup
        self.prepareNavigationPreferences = output.prepareNavigationPreferences
        self.device = profile.deviceModel.flatMap(MacDeviceModel.preset)
        self.isPrivate = profile.mode == .ephemeral
        self.accent = Self.palette[Int(profile.id.uuid.0) % Self.palette.count]
        self.deviceSimulation = device.map { DeviceSimulation(model: $0, diagnostics: diagnostics) }
        var details = [
            isPrivate ? L10n.text("临时环境 · 关闭窗口后不留任何网站数据") : L10n.text("持久环境 · 网站数据保存在这个环境里"),
            L10n.text("出站：") + outboundDescription,
        ]
        if let device { details.append(L10n.text("机型：") + device.name) }
        // 跟随代理时 profile 里已经是按出口 IP 解析出的语言和时区（RunnerMain 传进来的 effectiveProfile）。
        let region = [
            profile.languages.isEmpty ? nil : L10n.text("语言：") + profile.languages.joined(separator: ", "),
            profile.timeZoneIdentifier.map { L10n.text("时区：") + $0 },
        ].compactMap { $0 }
        if !region.isEmpty {
            let source = profile.followProxyLanguages || profile.followProxyTimeZone ? L10n.text("（跟随代理出口）") : ""
            details.append(region.joined(separator: " · ") + source)
        }
        self.startPageDetails = details
        super.init()
        if #available(macOS 15.4, *), let runtime = extensionRuntime as? WebExtensionRuntime {
            runtime.controller.delegate = self
        }
        downloads.onChange = { [weak self] in self?.controllers.forEach { $0.downloadsChanged() } }
    }

    // MARK: - 窗口与标签

    func start(url: URL?, background: Bool = false) {
        start(urls: url.map { [$0] } ?? [], background: background)
    }

    /// 启动页签共用一个窗口，全部挂好后再统一选中第一项并决定前后台显示，避免中途切页和窗口闪烁。
    func start(urls: [URL], background: Bool = false, info: ProfileStartInfo? = nil) {
        let first = openWindow(url: info == nil ? urls.first : nil, background: true)
        if let info {
            startupTabsKey = \.managerStartupTabs
            startInfo = info
            first.showProfileInfo(info)
        }
        first.window.center()
        var anchor = first
        for url in urls.dropFirst(info == nil ? 1 : 0) {
            anchor = appendStartupTab(after: anchor, url: url)
        }
        first.window.tabGroup?.selectedWindow = first.window
        if !background {
            NSApp.activate(ignoringOtherApps: true)
            first.window.makeKeyAndOrderFront(nil)
        }
    }

    /// Runner 入口在 `app.run()` 之前调这里：等 `applicationDidFinishLaunching` 完成再建窗并激活，
    /// 避免窗口在 AppKit 尚未完成启动握手前抢先订到前台而偶发无法响应点击。
    func scheduleStart(urls: [URL], background: Bool = false, info: ProfileStartInfo? = nil) {
        if didFinishLaunching {
            importInitialCookiesThenStart(urls: urls, background: background, info: info)
        } else {
            pendingStartup = (urls, background, info)
        }
    }

    private func importInitialCookiesThenStart(urls: [URL], background: Bool, info: ProfileStartInfo?) {
        let imports = workspace.pendingCookieImports
        do {
            guard let pending = try imports.load(for: profile.id) else {
                start(urls: urls, background: background, info: info)
                return
            }
            let result = try CookieImportParser.parse(pending.raw, defaultDomain: pending.targetDomain)
            Task {
                await DataStoreManager().importCookies(result.cookies, to: configuration.websiteDataStore.httpCookieStore)
                do {
                    try imports.remove(for: profile.id)
                    start(urls: urls, background: background, info: info)
                } catch {
                    cookieStartupFailed(error)
                }
            }
        } catch {
            cookieStartupFailed(error)
        }
    }

    private func cookieStartupFailed(_ error: Error) {
        FileHandle.standardError.write(Data("[cookie] 首次导入失败：\(error.localizedDescription)\n".utf8))
        NSApp.terminate(nil)
    }

    /// 仅供启动阶段批量挂入后续页签，不修改当前选中页签或窗口层级。
    private func appendStartupTab(after host: BrowserWindowController, url: URL?) -> BrowserWindowController {
        let controller = makeController(configuration: nil, contentSize: host.window.contentLayoutRect.size)
        host.window.addTabbedWindow(controller.window, ordered: .above)
        if #available(macOS 15.4, *) { extensionTabOpened(controller) }
        show(controller, url: url, popup: false, background: true)
        return controller
    }

    /// 新窗口。`configuration` 来自网页的 window.open（必须用它，opener 关系才在）；`contentSize` 是弹窗要求的尺寸。
    @discardableResult
    func openWindow(url: URL?, configuration popupConfiguration: WKWebViewConfiguration? = nil, contentSize: NSSize? = nil, background: Bool = false) -> BrowserWindowController {
        // 级联的参照窗口要在新窗口建出来之前取；当前是源代码窗口时退回最前面的浏览窗口，一个都没有就居中。
        let anchor = (keyController ?? frontmostController)?.window
        let host = anchor?.screen.flatMap { DeviceSimulation.displayWorkAreas(for: $0)?.host.size }
        let model = contentSize == nil && popupConfiguration == nil ? device : nil
        let size = contentSize ?? model.map { ViewportFit.estimated(for: $0, host: host).actual } ?? newWindowContentSize()
        let controller = makeController(configuration: popupConfiguration, contentSize: size)
        if let device, popupConfiguration != nil || contentSize == nil {
            controller.fitInitialViewport(to: device, host: host)
        }
        if let anchor {
            controller.window.setFrameTopLeftPoint(anchor.cascadeTopLeft(from: NSPoint(x: anchor.frame.minX, y: anchor.frame.maxY)))
        } else {
            controller.window.center()
        }
        // 系统设置「首选标签页打开文稿」为「始终」时，.automatic 会把新窗口并进当前窗口当标签：
        // 显示前临时禁止合并，显示后恢复（⌘T、拖动合并、合并所有窗口照常），⌘N 永远是独立窗口。
        controller.window.tabbingMode = .disallowed
        if #available(macOS 15.4, *) { extensionWindowOpened(controller) }
        if background {
            controller.window.orderBack(nil)
        } else {
            controller.window.makeKeyAndOrderFront(nil)
        }
        controller.window.tabbingMode = .automatic
        show(controller, url: url, popup: popupConfiguration != nil, background: background)
        return controller
    }

    /// 在 `host` 所在窗口里加一个标签。`background` 为 true 时不切过去（⌘点按链接）。
    @discardableResult
    func openTab(in host: BrowserWindowController?, url: URL?, configuration popupConfiguration: WKWebViewConfiguration? = nil, background: Bool = false) -> BrowserWindowController {
        guard let host else { return openWindow(url: url, configuration: popupConfiguration, background: background) }
        let controller = makeController(configuration: popupConfiguration, contentSize: host.window.contentLayoutRect.size)
        host.window.addTabbedWindow(controller.window, ordered: .above)
        if #available(macOS 15.4, *) { extensionTabOpened(controller) }
        // 显式设选中的标签：后台打开时留在原标签，前台打开时切到新标签。
        host.window.tabGroup?.selectedWindow = background ? host.window : controller.window
        if background {
            if host.window.isKeyWindow {
                host.window.makeKeyAndOrderFront(nil)
            } else {
                host.window.orderBack(nil)
            }
        } else {
            controller.window.makeKeyAndOrderFront(nil)
        }
        show(controller, url: url, popup: popupConfiguration != nil, background: background)
        return controller
    }

    /// 网页打开的视图（window.open、target=_blank、右键「在新标签页 / 新窗口中打开」）由 WebKit 自己载入：
    /// 不显示起始页，也不把焦点交给地址栏（否则地址栏停在空白编辑状态，后台标签切过去时还会被抢焦点）。
    private func show(_ controller: BrowserWindowController, url: URL?, popup: Bool, background: Bool) {
        // 级联定位或并入标签组后才知道所属屏幕；首次载入前同步应用，后续由窗口事件驱动。
        if let deviceSimulation { controller.startDeviceSimulation(deviceSimulation) }
        logCapabilities(for: controller.report)
        guard popup else { return controller.load(url) }
        controller.updateState()
        if !background { controller.window.makeFirstResponder(controller.webView) }
    }

    func logCapabilities(for report: PrivacyCapabilityReport) {
        for line in capabilityLogLines(for: report) { print("[capability] \(line)") }
    }

    private func makeController(configuration popupConfiguration: WKWebViewConfiguration?, contentSize: NSSize) -> BrowserWindowController {
        let popupReport = popupConfiguration.map { alignPopupConfiguration($0) }
        let webView = makeWebView(configuration: popupConfiguration)
        let controller = BrowserWindowController(session: self, webView: webView, contentSize: contentSize, isPopup: popupConfiguration != nil)
        if let popupReport {
            for (feature, state) in popupReport.states { controller.report.set(state, for: feature) }
        }
        controllers.append(controller)
        if !downloads.items.isEmpty { controller.downloadsChanged() }
        return controller
    }

    func capabilityLogLines(for report: PrivacyCapabilityReport) -> [String] {
        // 已关闭的标签也可能打过最后一条日志，不能拿存活窗口的状态去重。
        let state = report[.deviceModel]
        defer { lastLoggedDeviceState = state }
        guard let previous = lastLoggedDeviceState else { return report.lines() }
        guard previous != state else { return [] }
        return ["\(PrivacyFeature.deviceModel.rawValue): \(state.summary)"]
    }

    private func makeWebView(configuration popupConfiguration: WKWebViewConfiguration?) -> BrowserWebView {
        // 网页打开的视图必须原样用 WebKit 交来的配置（window.opener 在里面），只在它上面补齐页面级设置。
        let webView = BrowserWebView(frame: NSRect(origin: .zero, size: Self.defaultContentSize), configuration: popupConfiguration ?? configuration)
        webView.allowsBackForwardNavigationGestures = true
        webView.allowsMagnification = true
        webView.isInspectable = inspectable
        WebViewSPI.setDeveloperExtrasEnabled(inspectable, on: webView.configuration.preferences)
        return webView
    }

    /// 4 参数导航决策回调放行前调用，见 `WebViewConfigurationFactory.Output.prepareNavigationPreferences`。
    func alignNavigationPreferences(_ preferences: WKWebpagePreferences) {
        prepareNavigationPreferences(preferences)
    }

    /// 本会话里生效的项，在弹窗上没生效就记一行日志（逐项明细不打，每个弹窗都会走一遍）。
    private func alignPopupConfiguration(_ popupConfiguration: WKWebViewConfiguration) -> PrivacyCapabilityReport {
        let popup = preparePopup(popupConfiguration)
        lastPopupReport = popup
        for feature in [PrivacyFeature.advancedPrivacyProtections, .webRTCDisabled, .safariAPIs, .webGPU]
        where report[feature].name == "active" && popup[feature].name != "active" {
            FileHandle.standardError.write(Data("[spi] popup：\(feature.rawValue) \(popup[feature].summary)\n".utf8))
        }
        return popup
    }

    /// 跟随系统时沿用当前窗口或默认大小。
    private func newWindowContentSize() -> NSSize {
        if let key = NSApp.keyWindow, let controller = controllers.first(where: { $0.window === key }) {
            return controller.window.contentLayoutRect.size
        }
        return Self.defaultContentSize
    }

    // MARK: - 机型视口

    struct ViewportFit: Equatable {
        /// target 已经扣过目标工作区的窗口装饰，只有宿主进一步限制才算降级。
        let target: CGSize
        let actual: CGSize
        var isScaled: Bool { actual != target }

        @MainActor
        static func estimated(for model: MacDeviceModel, host: CGSize? = nil, chrome: CGSize? = nil) -> Self {
            let host = host ?? DeviceSimulation.hostVisibleFrame.size
            let chrome = chrome ?? CGSize(width: 0, height: BrowserWindowController.chromeHeight)
            func viewport(in workspace: CGSize) -> CGSize {
                model.viewport(fitting: CGSize(width: workspace.width - chrome.width, height: workspace.height - chrome.height))
            }
            let target = viewport(in: model.availableSize)
            // 已经放得下时不再按舍入后的尺寸二次缩放（恰好放下也不丢一个点）。
            guard host.width > chrome.width, host.height > chrome.height,
                  host.width < target.width + chrome.width || host.height < target.height + chrome.height else {
                return Self(target: target, actual: target)
            }
            return Self(target: target, actual: viewport(in: host))
        }
    }

    /// 机型模拟本身的结论 + 视口缩放：没缩放时原样返回；缩放过时 active 降为 degraded，并写明目标与实际视口。
    static func deviceModelState(simulation: CapabilityState?, fit: ViewportFit?) -> CapabilityState? {
        guard let fit, fit.isScaled else { return simulation }
        let scaling = L10n.text(
            "目标视口 %lld×%lld，屏幕放不下，实际视口缩小为 %lld×%lld",
            Int(fit.target.width), Int(fit.target.height), Int(fit.actual.width), Int(fit.actual.height)
        )
        switch simulation {
        case .unavailable(let text)?: return .unavailable("\(text)；\(scaling)")
        case .active(let text)?, .degraded(let text)?, .unverified(let text)?: return .degraded("\(text)；\(scaling)")
        case .notRequested?, nil: return .degraded(scaling)
        }
    }

    /// 还开着的标签（测试和诊断用）。
    var openControllers: [BrowserWindowController] { controllers }

    @available(macOS 15.4, *)
    fileprivate func extensionWindow(for window: NSWindow) -> BrowserExtensionWindow? {
        guard extensionRuntime is WebExtensionRuntime else { return nil }
        if let existing = extensionWindows.first(where: { $0.contains(window) }) { return existing }
        let extensionWindow = BrowserExtensionWindow(session: self, anchor: window)
        extensionWindows.append(extensionWindow)
        return extensionWindow
    }

    @available(macOS 15.4, *)
    private func openExtensionWindows() -> [BrowserExtensionWindow] {
        var seen = Set<ObjectIdentifier>()
        return controllers.compactMap { controller in
            guard let window = extensionWindow(for: controller.window), seen.insert(ObjectIdentifier(window)).inserted else { return nil }
            return window
        }
    }

    @available(macOS 15.4, *)
    func extensionWindowOpened(_ controller: BrowserWindowController) {
        guard let window = extensionWindow(for: controller.window) else { return }
        extensionRuntime?.didOpenWindow(window)
        extensionRuntime?.didOpenTab(controller)
    }

    @available(macOS 15.4, *)
    func extensionTabOpened(_ controller: BrowserWindowController) {
        guard extensionWindow(for: controller.window) != nil else { return }
        extensionRuntime?.didOpenTab(controller)
    }

    @available(macOS 15.4, *)
    func extensionControllerBecameKey(_ controller: BrowserWindowController) {
        guard let window = extensionWindow(for: controller.window) else { return }
        let previous = activeExtensionTab
        if previous !== controller {
            extensionRuntime?.didActivateTab(controller, previousActiveTab: previous)
            activeExtensionTab = controller
        }
        extensionRuntime?.didFocusWindow(window)
    }

    @available(macOS 15.4, *)
    func extensionControllerWillClose(_ controller: BrowserWindowController) {
        guard let window = extensionWindow(for: controller.window) else { return }
        let closesWindow = controller.tabs.count == 1
        extensionRuntime?.didCloseTab(controller, windowIsClosing: closesWindow)
        if closesWindow {
            extensionRuntime?.didCloseWindow(window)
            extensionWindows.removeAll { $0 === window }
        } else if window.anchor === controller.window,
                  let survivor = controller.tabs.first(where: { $0 !== controller.window }) {
            window.anchor = survivor
        }
        if activeExtensionTab === controller { activeExtensionTab = nil }
    }

    func controllerClosed(_ controller: BrowserWindowController) {
        controllers.removeAll { $0 === controller }
    }

    // MARK: - 最近关闭的标签

    /// 标签关闭时记下它的网址（起始页、about: 不记），最多留 `closedTabLimit` 个。
    func recordClosedTab(_ url: URL?) {
        guard let url, let scheme = url.scheme?.lowercased(), scheme != "about" else { return }
        closedTabURLs.append(url)
        if closedTabURLs.count > Self.closedTabLimit { closedTabURLs.removeFirst(closedTabURLs.count - Self.closedTabLimit) }
    }

    /// ⇧⌘T：在 `host` 所在窗口（没有就是当前窗口，再没有就新建窗口）恢复最近关闭的标签。
    @discardableResult
    func reopenClosedTab(in host: BrowserWindowController?) -> BrowserWindowController? {
        guard let url = closedTabURLs.popLast() else { return nil }
        if let host = host ?? keyController ?? frontmostController {
            return openTab(in: host, url: url)
        }
        return openWindow(url: url)
    }

    // MARK: - 历史记录与上次会话

    /// 所有开着的标签要恢复的网址：按窗口、窗口里按标签顺序；起始页和非网页不算。
    var openTabURLs: [URL] {
        var seen = Set<ObjectIdentifier>()
        var urls: [URL] = []
        for controller in controllers {
            for window in controller.tabs where seen.insert(ObjectIdentifier(window)).inserted {
                if let url = controllers.first(where: { $0.window === window })?.sessionURL { urls.append(url) }
            }
        }
        return urls
    }

    /// 环境关闭时记下开着的标签，下次「重新打开上次会话的所有标签页」用。临时环境不留。
    func saveLastSession(_ urls: [URL]) {
        guard !isPrivate else { return }
        history.setLastSessionTabURLs(urls)
    }

    /// 在 `host` 所在窗口（没有就是当前窗口，再没有就新建窗口）恢复上次会话的标签。
    /// 当前标签还是空白起始页时第一个网址就开在它里面。
    @discardableResult
    func restoreLastSession(in host: BrowserWindowController?) -> [BrowserWindowController] {
        let urls = history.lastSessionTabURLs
        guard let first = urls.first else { return [] }
        var opened: [BrowserWindowController] = []
        var anchor: BrowserWindowController
        if let host = host ?? keyController ?? frontmostController {
            if host.isBlankStartPage {
                host.openURL(first)
                opened.append(host)
            } else {
                opened.append(openTab(in: host, url: first))
            }
            anchor = host
        } else {
            anchor = openWindow(url: first)
            opened.append(anchor)
        }
        for url in urls.dropFirst() {
            let tab = openTab(in: anchor, url: url, background: true)
            opened.append(tab)
            anchor = tab
        }
        return opened
    }

    /// 「清除历史记录…」的确认框。
    func makeClearHistoryAlert() -> NSAlert {
        let alert = NSAlert()
        alert.messageText = L10n.text("确定要清除环境「%@」的所有历史记录吗？", profile.name)
        alert.informativeText = L10n.text("浏览记录和上次会话的标签页都会删除，网站数据和登录状态不受影响。")
        alert.addButton(withTitle: L10n.text("清除历史记录"))
        alert.addButton(withTitle: L10n.text("取消")).keyEquivalent = "\u{1b}"
        return alert
    }

    // MARK: - 关闭前确认

    /// 「关闭窗口前询问」，默认开启。
    var confirmsBeforeClose: Bool {
        get { preferences.object(forKey: Self.confirmBeforeCloseKey) as? Bool ?? true }
        set { preferences.set(newValue, forKey: Self.confirmBeforeCloseKey) }
    }

    /// 用户主动关窗口 / 退出时要不要先确认：开关打开时，关掉的是环境的最后一个窗口（或 ⌘Q），
    /// 或窗口里有多个标签，或正在浏览网页（不是空白起始页）就问；只关多标签窗口里的一个标签不问（和 Safari 一样）。
    static func shouldConfirmBeforeClose(enabled: Bool, tabCount: Int, browsingPage: Bool, closesEnvironment: Bool) -> Bool {
        guard enabled, tabCount > 0 else { return false }
        return closesEnvironment || tabCount > 1 || browsingPage
    }

    /// 确认框的标题和说明。
    static func closeConfirmationText(profileName: String, isPrivate: Bool, tabCount: Int, closesEnvironment: Bool) -> (message: String, informative: String) {
        var lines: [String] = []
        if tabCount > 1 { lines.append(L10n.text("当前共有 %lld 个打开的标签页。", tabCount)) }
        switch (closesEnvironment, isPrivate) {
        case (true, false): lines.append(L10n.text("已自动保存当前打开的标签页与登录状态，下次可在「历史记录」中一键恢复。"))
        case (true, true): lines.append(L10n.text("这是临时无痕环境，关闭后所有网站数据将立即销毁。"))
        case (false, false): lines.append(L10n.text("网站数据和登录状态保留在这个环境里，关掉的网页可在「历史记录」中找到。"))
        case (false, true): lines.append(L10n.text("环境的其他窗口还开着，网站数据保留到环境关闭为止。"))
        }
        return (L10n.text("确认关闭环境「%@」的浏览窗口吗？", profileName), lines.joined(separator: "\n"))
    }

    /// Safari 风格的确认框：「关闭」是默认按钮（回车），「取消」接 Esc，附「不再询问（直接关闭）」。
    func makeCloseConfirmationAlert(tabCount: Int, closesEnvironment: Bool) -> NSAlert {
        let text = Self.closeConfirmationText(profileName: profile.name, isPrivate: isPrivate, tabCount: tabCount, closesEnvironment: closesEnvironment)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = text.message
        alert.informativeText = text.informative
        alert.addButton(withTitle: L10n.text("关闭"))
        alert.addButton(withTitle: L10n.text("取消")).keyEquivalent = "\u{1b}"
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = L10n.text("不再询问（直接关闭）")
        return alert
    }

    /// 确认框的结果：选了「关闭」返回 true；同时勾了「不再询问」就关掉开关。
    func acceptCloseConfirmation(_ alert: NSAlert, response: NSApplication.ModalResponse) -> Bool {
        guard response == .alertFirstButtonReturn else { return false }
        if alert.suppressionButton?.state == .on { confirmsBeforeClose = false }
        return true
    }

    @objc func toggleConfirmBeforeClose(_ sender: Any?) { confirmsBeforeClose.toggle() }

    private var keyController: BrowserWindowController? {
        guard let key = NSApp.keyWindow else { return nil }
        return controllers.first { $0.window === key }
    }

    /// 最前面的浏览窗口（当前 key window 是源代码窗口等非浏览窗口时用它）；都不在屏幕上时取最后打开的。
    var frontmostController: BrowserWindowController? {
        for window in NSApp.orderedWindows {
            if let controller = controllers.first(where: { $0.window === window }) { return controller }
        }
        return controllers.last
    }

    // MARK: - 循环显示窗口

    /// 本环境可见的窗口组，从前到后。
    func windowGroups() -> [NSWindow] {
        // 源代码窗口也算本环境的窗口，⌘` 可以在它和浏览窗口之间切换。
        let mine = Set(controllers.map { ObjectIdentifier($0.window) } + sourceWindows.map { ObjectIdentifier($0.window) })
        return WindowCycler.groups(NSApp.orderedWindows.filter { mine.contains(ObjectIdentifier($0)) && $0.isVisible })
    }

    /// ⌘` / ⌘·：本环境有两个以上窗口时在它们之间轮换，否则切到别的 Safarier 进程（其它环境或管理器）。
    func cycleWindows(forward: Bool) {
        let groups = windowGroups()
        if let target = WindowCycler.target(in: groups, forward: forward) {
            if !forward { groups.first?.orderBack(nil) }
            target.makeKeyAndOrderFront(nil)
        } else if !WindowCycler.activateOtherSafarier(forward: forward) {
            NSSound.beep()
        }
    }

    // MARK: - 页面源代码

    func showSource(_ source: String, title: String, url: URL?, relativeTo parent: NSWindow?) {
        let controller = PageSourceWindowController(source: source, title: title, url: url)
        controller.onClose = { [weak self] closed in self?.sourceWindows.removeAll { $0 === closed } }
        sourceWindows.append(controller)
        controller.show(relativeTo: parent)
    }

    // MARK: - 没有窗口时的菜单动作

    @objc func newWindow(_ sender: Any?) { openWindow(url: nil) }
    /// 当前是源代码窗口时，⌘T / ⌘L 交给最前面的浏览窗口；一个浏览窗口都没有才新建窗口。
    @objc func newTab(_ sender: Any?) {
        if let host = frontmostController {
            openTab(in: host, url: nil)
        } else {
            openWindow(url: nil)
        }
    }
    @objc func focusLocation(_ sender: Any?) {
        if let host = frontmostController {
            host.window.makeKeyAndOrderFront(nil)
            host.focusLocation(sender)
        } else {
            openWindow(url: nil)
        }
    }
    @objc func reopenClosedTab(_ sender: Any?) { reopenClosedTab(in: nil) }
    @objc func restoreLastSession(_ sender: Any?) { restoreLastSession(in: nil) }
    /// 没有浏览窗口时：⌘Y 新开一个窗口显示历史记录，最近访问在新窗口里打开。
    @objc func showHistory(_ sender: Any?) {
        (frontmostController ?? openWindow(url: nil)).displayHistory()
    }
    @objc func openHistoryEntry(_ sender: Any?) {
        guard let url = (sender as? NSMenuItem)?.representedObject as? URL else { return }
        if let host = frontmostController {
            host.openURL(url)
        } else {
            openWindow(url: url)
        }
    }
    @objc func clearHistory(_ sender: Any?) {
        if let host = frontmostController { return host.clearHistory(sender) }
        if makeClearHistoryAlert().runModal() == .alertFirstButtonReturn { history.clear() }
    }
    @objc func cycleWindowsForward(_ sender: Any?) { cycleWindows(forward: true) }
    @objc func cycleWindowsBackward(_ sender: Any?) { cycleWindows(forward: false) }
    @objc func openManager(_ sender: Any?) {
        ManagerLauncher.openOrWakeManager(workspace: workspace)
    }

    // MARK: - 网站登录

    /// 管理器可以在浏览器打开期间修改或移除账号，不用启动时的旧引用填充。
    func refreshAccounts() throws {
        guard let saved = try workspace.profiles.record(id: profile.id) else { throw RepositoryError.notFound(profile.id) }
        updateAccounts(saved.accounts)
    }

    func websiteLogins(for host: String) throws -> [ProfilePlatformAccount] {
        try refreshAccounts()
        return profile.accounts.filter { $0.matchesLoginHost(host) }
    }

    private func updateAccounts(_ accounts: [ProfilePlatformAccount]) {
        guard profile.accounts != accounts else { return }
        profile.accounts = accounts
        startInfo?.profile.accounts = accounts
    }

    func saveWebsiteLogin(_ draft: ProfileAccountDraft, replacing original: ProfilePlatformAccount?, host: String) throws -> ProfilePlatformAccount {
        let account = try draft.validated(original: original)
        guard account.matchesLoginHost(host), !account.username.isEmpty, !draft.password.isEmpty else { throw ProfileAccountError.missingSecret }
        var secrets: [UUID: String] = [:]
        draft.addSecrets(to: &secrets)
        let accounts = try workspace.profiles.mutate(id: profile.id, accountSecrets: secrets, credentials: loginCredentials) { latest in
            if let original {
                guard let index = latest.accounts.firstIndex(of: original), account.id == original.id else { throw ProfileQuickEditError.fieldChanged }
                latest.accounts[index] = account
            } else {
                guard !latest.accounts.contains(where: { $0.matchesLoginHost(host) && $0.username == account.username }) else {
                    throw WebsiteLoginError.duplicate
                }
                latest.accounts.append(account)
            }
            return latest.accounts
        }
        updateAccounts(accounts)
        onProfilesDidChange(ProfilesSyncNotification.workspaceScope(for: workspace.root))
        return account
    }

    // MARK: - ⌘D 启动页签写入与撤销

    /// 读取当前环境在磁盘上的最新启动页签；读取失败时回落到内存快照。
    func latestStartupTabs() -> [StartupTab] {
        ((try? workspace.profiles.record(id: profile.id)) ?? profile)[keyPath: startupTabsKey]
    }

    /// 在跨进程文件锁内原子添加或重新启用启动页签，同步会话首页状态并通知环境管理器实时刷新。
    @discardableResult
    func addOrReenableStartupTab(
        url: URL,
        position: StartupTabInsertionPosition,
        reenableTabID: UUID? = nil
    ) throws -> StartupTabSaveResult {
        do {
            let result = try workspace.profiles.mutate(id: profile.id) { persisted -> StartupTabSaveResult in
                var tabs = persisted[keyPath: startupTabsKey]
                defer { persisted[keyPath: startupTabsKey] = tabs }
                if let reenableTabID,
                   let existingIndex = tabs.firstIndex(where: { $0.id == reenableTabID && !$0.isEnabled }) {
                    var tab = tabs[existingIndex]
                    tab.isEnabled = true
                    if position == .home && existingIndex != 0 {
                        tabs.remove(at: existingIndex)
                        tabs.insert(tab, at: 0)
                    } else {
                        tabs[existingIndex] = tab
                    }
                    return StartupTabSaveResult(
                        undoToken: .reenabled(tabID: tab.id, previousIndex: existingIndex),
                        totalCount: tabs.count,
                        wasReenabled: true,
                        setAsHome: position == .home,
                        updatedTabs: tabs
                    )
                }

                let newTab = StartupTab(url: url, isEnabled: true)
                if position == .home {
                    tabs.insert(newTab, at: 0)
                } else {
                    tabs.append(newTab)
                }
                return StartupTabSaveResult(
                    undoToken: .added(tabID: newTab.id),
                    totalCount: tabs.count,
                    wasReenabled: false,
                    setAsHome: position == .home,
                    updatedTabs: tabs
                )
            }
            profile[keyPath: startupTabsKey] = result.updatedTabs
            onProfilesDidChange(ProfilesSyncNotification.workspaceScope(for: workspace.root))
            return result
        } catch RepositoryError.notFound {
            throw StartupTabShortcutError.profileNotFound
        } catch {
            throw StartupTabShortcutError.saveFailed(error.localizedDescription)
        }
    }

    /// 原子回滚最近一次 ⌘D 启动页签写入（按 tabID 精准撤销，不影响管理器期间修改的其他条目）。
    @discardableResult
    func undoStartupTabChange(_ token: StartupTabUndoToken) throws -> [StartupTab] {
        do {
            let updatedTabs = try workspace.profiles.mutate(id: profile.id) { persisted -> [StartupTab] in
                var tabs = persisted[keyPath: startupTabsKey]
                defer { persisted[keyPath: startupTabsKey] = tabs }
                switch token {
                case .added(let tabID):
                    tabs.removeAll { $0.id == tabID }
                case .reenabled(let tabID, let previousIndex):
                    if let currentIndex = tabs.firstIndex(where: { $0.id == tabID }) {
                        var tab = tabs.remove(at: currentIndex)
                        tab.isEnabled = false
                        let targetIndex = min(max(0, previousIndex), tabs.count)
                        tabs.insert(tab, at: targetIndex)
                    }
                }
                return tabs
            }
            profile[keyPath: startupTabsKey] = updatedTabs
            onProfilesDidChange(ProfilesSyncNotification.workspaceScope(for: workspace.root))
            return updatedTabs
        } catch RepositoryError.notFound {
            throw StartupTabShortcutError.profileNotFound
        } catch {
            throw StartupTabShortcutError.saveFailed(error.localizedDescription)
        }
    }

    /// 打开后右键菜单里有「检查元素」。对网页不可见。
    @objc func toggleInspectable(_ sender: Any?) {
        setInspectable(!inspectable)
    }

    /// 改所有已开标签的 isInspectable 和 developerExtras；之后新开的窗口在 makeWebView 里跟着这个值。
    func setInspectable(_ value: Bool) {
        inspectable = value
        WebViewSPI.setDeveloperExtrasEnabled(value, on: configuration.preferences)
        controllers.forEach {
            $0.webView.isInspectable = value
            WebViewSPI.setDeveloperExtrasEnabled(value, on: $0.webView.configuration.preferences)
        }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(toggleInspectable(_:)):
            item.state = inspectable ? .on : .off
            return true
        case #selector(reopenClosedTab(_:)):
            return !closedTabURLs.isEmpty
        case #selector(restoreLastSession(_:)):
            return !history.lastSessionTabURLs.isEmpty
        case #selector(clearHistory(_:)):
            return !history.entries.isEmpty || !history.lastSessionTabURLs.isEmpty
        case #selector(toggleConfirmBeforeClose(_:)):
            item.state = confirmsBeforeClose ? .on : .off
            return true
        case #selector(newWindow(_:)), #selector(newTab(_:)), #selector(focusLocation(_:)),
             #selector(cycleWindowsForward(_:)), #selector(cycleWindowsBackward(_:)),
             #selector(showHistory(_:)), #selector(openHistoryEntry(_:)), #selector(openManager(_:)):
            return true
        default:
            return false
        }
    }

    // MARK: - NSApplicationDelegate

    func applicationDidFinishLaunching(_ notification: Notification) {
        didFinishLaunching = true
        // 新安装后同时启动多个环境时，过早设置的图标可能被系统的默认图标覆盖。
        if let dockIcon { NSApp.applicationIconImage = dockIcon }
        guard let startup = pendingStartup else { return }
        pendingStartup = nil
        importInitialCookiesThenStart(urls: startup.urls, background: startup.background, info: startup.info)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { openWindow(url: nil) }
        return true
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        let item = NSMenuItem(title: L10n.text("打开环境管理器"), action: #selector(openManager(_:)), keyEquivalent: "")
        item.target = self
        menu.addItem(item)
        return menu
    }

    /// ⌘Q（菜单、Dock）：开关打开且还有浏览窗口时，在最前面的窗口上先确认。
    /// 注销、重启、关机发来的退出不问；管理器结束环境用信号，不经过这里。
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let browsing = controllers.contains { $0.displayURL != nil }
        guard Self.shouldConfirmBeforeClose(enabled: confirmsBeforeClose, tabCount: controllers.count, browsingPage: browsing, closesEnvironment: true),
              !Self.isSystemInitiatedQuit, let host = keyController ?? frontmostController else { return .terminateNow }
        guard host.window.attachedSheet == nil else { return .terminateCancel }
        host.presentCloseConfirmation(tabCount: controllers.count, closesEnvironment: true) { [weak self] confirmed in
            self?.replyToTermination(confirmed)
        }
        return .terminateLater
    }

    /// 退出是不是注销 / 重启 / 关机带来的（Apple 事件里带着退出原因）。
    private static var isSystemInitiatedQuit: Bool {
        NSAppleEventManager.shared().currentAppleEvent?.attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason)) != nil
    }

    func applicationWillTerminate(_ notification: Notification) {
        // ⌘Q 时窗口都还开着：记下全部标签。关掉最后一个窗口时已经在关窗口那里记过了。
        if !controllers.isEmpty { saveLastSession(openTabURLs) }
        RunnerMain.stopSingbox()
    }
}

extension BrowserSession: NSMenuItemValidation {}

func nativeMessageResponse(hostURL: URL, arguments: [String] = [], requestBody: String, errorDomain: String, missingHostMessage: String) throws -> [String: Any] {
    guard FileManager.default.isExecutableFile(atPath: hostURL.path) else {
        throw NSError(
            domain: errorDomain,
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: missingHostMessage]
        )
    }

    let process = Process()
    let input = Pipe()
    let output = Pipe()
    let errors = Pipe()
    process.executableURL = hostURL
    process.arguments = arguments
    process.standardInput = input
    process.standardOutput = output
    process.standardError = errors
    try process.run()

    let body = Data(requestBody.utf8)
    let size = UInt32(body.count)
    var frame = Data([
        UInt8(size & 0xff), UInt8((size >> 8) & 0xff),
        UInt8((size >> 16) & 0xff), UInt8((size >> 24) & 0xff),
    ])
    frame.append(body)
    do {
        try input.fileHandleForWriting.write(contentsOf: frame)
        try input.fileHandleForWriting.close()
    } catch {
        process.terminate()
        throw error
    }

    let response = output.fileHandleForReading.readDataToEndOfFile()
    let detail = String(data: errors.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        let message = detail.flatMap { $0.isEmpty ? nil : $0 } ?? "Native Messaging 辅助程序连接失败。"
        throw NSError(
            domain: errorDomain,
            code: Int(process.terminationStatus),
            userInfo: [NSLocalizedDescriptionKey: message]
        )
    }
    guard response.count >= 4 else {
        throw NSError(domain: errorDomain, code: 2, userInfo: [NSLocalizedDescriptionKey: "Native Messaging 辅助程序返回了空响应。"])
    }
    let bytes = [UInt8](response.prefix(4))
    let length = Int(bytes[0]) | Int(bytes[1]) << 8 | Int(bytes[2]) << 16 | Int(bytes[3]) << 24
    guard length == response.count - 4,
          let value = try JSONSerialization.jsonObject(with: response.dropFirst(4)) as? [String: Any] else {
        throw NSError(domain: errorDomain, code: 3, userInfo: [NSLocalizedDescriptionKey: "Native Messaging 辅助程序响应格式无效。"])
    }
    return value
}

private func passkeyNativeMessageResponse(type: String, license: String? = nil) throws -> [String: Any] {
    let hostURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/PasskeySimulator/pksim-native-host")
    let requestBody: String
    switch type {
    case "getInstallId": requestBody = #"{"type":"getInstallId"}"#
    case "getLicense": requestBody = #"{"type":"getLicense"}"#
    case "setLicense":
        guard let license, validSharedLicenseCode(license) else {
            throw NSError(domain: "PasskeySimulatorNativeMessaging", code: 4, userInfo: [NSLocalizedDescriptionKey: "共享授权码格式无效。"])
        }
        requestBody = "{\"type\":\"setLicense\",\"license\":\"\(license)\"}"
    default:
        throw NSError(domain: "PasskeySimulatorNativeMessaging", code: 5, userInfo: [NSLocalizedDescriptionKey: "不支持此 Native Messaging 请求。"])
    }
    return try nativeMessageResponse(
        hostURL: hostURL,
        arguments: ["chrome-extension://kdppecbmffcdpkcammlmcmdjihnecjbi/"],
        requestBody: requestBody,
        errorDomain: "PasskeySimulatorNativeMessaging",
        missingHostMessage: "请先运行 `bash native-host/install.sh` 安装 Passkey Simulator Native Messaging 辅助程序，再重启起源浏览器。"
    )
}

private func validSharedLicenseCode(_ code: String) -> Bool {
    code.hasPrefix("LD1.") && code.utf8.count <= 4096 && code.utf8.allSatisfy { byte in
        (byte >= 48 && byte <= 57) || (byte >= 65 && byte <= 90)
            || (byte >= 97 && byte <= 122) || byte == 46 || byte == 45 || byte == 95
    }
}

func taxHelperNativeMessageResponse(type: String, code: String? = nil) throws -> [String: Any] {
    let hostURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/TaxHelper/native_host")
    let requestBody: String
    switch type {
    case "getDeviceId": requestBody = #"{"type":"getDeviceId"}"#
    case "getLicenseCode": requestBody = #"{"type":"getLicenseCode"}"#
    case "setLicenseCode":
        guard let code, validSharedLicenseCode(code) else {
            throw NSError(domain: "TaxHelperNativeMessaging", code: 4, userInfo: [NSLocalizedDescriptionKey: "共享授权码格式无效。"])
        }
        requestBody = "{\"type\":\"setLicenseCode\",\"code\":\"\(code)\"}"
    default:
        throw NSError(domain: "TaxHelperNativeMessaging", code: 5, userInfo: [NSLocalizedDescriptionKey: "不支持此 Native Messaging 请求。"])
    }
    return try nativeMessageResponse(
        hostURL: hostURL,
        requestBody: requestBody,
        errorDomain: "TaxHelperNativeMessaging",
        missingHostMessage: "请先在项目目录运行 `./install-native-host.sh --safari` 安装 TaxHelper 授权 ID 辅助程序，再重启起源浏览器。"
    )
}

@available(macOS 15.4, *)
extension BrowserSession: WKWebExtensionControllerDelegate {
    func webExtensionController(_ controller: WKWebExtensionController, openWindowsFor context: WKWebExtensionContext) -> [any WKWebExtensionWindow] {
        let windows = openExtensionWindows()
        guard let key = NSApp.keyWindow, let focused = extensionWindow(for: key) else { return windows }
        return [focused] + windows.filter { $0 !== focused }
    }

    func webExtensionController(_ controller: WKWebExtensionController, focusedWindowFor context: WKWebExtensionContext) -> (any WKWebExtensionWindow)? {
        guard let key = NSApp.keyWindow else { return nil }
        return extensionWindow(for: key)
    }

    func webExtensionController(_ controller: WKWebExtensionController, openNewTabUsing configuration: WKWebExtension.TabConfiguration, for context: WKWebExtensionContext, completionHandler: @escaping (any WKWebExtensionTab?, (any Error)?) -> Void) {
        let host = (configuration.window as? BrowserExtensionWindow)?.selectedController
        let tab = openTab(in: host, url: configuration.url, background: !configuration.shouldBeActive)
        completionHandler(tab, nil)
    }

    func webExtensionController(_ controller: WKWebExtensionController, sendMessage message: Any, toApplicationWithIdentifier applicationIdentifier: String?, for context: WKWebExtensionContext, replyHandler: @escaping (Any?, (any Error)?) -> Void) {
        let type = (message as? [String: Any])?["type"] as? String
        switch (applicationIdentifier, type) {
        case ("com.passkeysimulator.install_id", let type?) where ["getInstallId", "getLicense"].contains(type):
            do {
                replyHandler(try passkeyNativeMessageResponse(type: type), nil)
            } catch {
                replyHandler(nil, error)
            }
        case ("com.passkeysimulator.install_id", "setLicense"):
            do {
                let license = (message as? [String: Any])?["license"] as? String
                replyHandler(try passkeyNativeMessageResponse(type: "setLicense", license: license), nil)
            } catch {
                replyHandler(nil, error)
            }
        case ("com.taxhelper.install_id", let type?) where ["getDeviceId", "getLicenseCode"].contains(type):
            do {
                replyHandler(try taxHelperNativeMessageResponse(type: type), nil)
            } catch {
                replyHandler(nil, error)
            }
        case ("com.taxhelper.install_id", "setLicenseCode"):
            do {
                let code = (message as? [String: Any])?["code"] as? String
                replyHandler(try taxHelperNativeMessageResponse(type: "setLicenseCode", code: code), nil)
            } catch {
                replyHandler(nil, error)
            }
        default:
            replyHandler(nil, NSError(domain: "NativeMessaging", code: 4, userInfo: [NSLocalizedDescriptionKey: "不支持此 Native Messaging 请求。"]))
        }
    }
}

@MainActor
private final class BrowserExtensionWindow: NSObject {
    unowned let session: BrowserSession
    weak var anchor: NSWindow?

    init(session: BrowserSession, anchor: NSWindow) {
        self.session = session
        self.anchor = anchor
    }

    fileprivate func contains(_ window: NSWindow) -> Bool {
        guard let anchor else { return false }
        return (anchor.tabGroup?.windows ?? [anchor]).contains { $0 === window }
    }

    private var tabs: [BrowserWindowController] {
        guard let anchor else { return [] }
        let windows = anchor.tabGroup?.windows ?? [anchor]
        return windows.compactMap { window in session.openControllers.first { $0.window === window } }
    }

    fileprivate var selectedController: BrowserWindowController? {
        guard let anchor else { return nil }
        let selected = anchor.tabGroup?.selectedWindow ?? anchor
        return tabs.first { $0.window === selected } ?? tabs.first
    }

}

@available(macOS 15.4, *)
extension BrowserExtensionWindow: WKWebExtensionWindow {
    func tabs(for context: WKWebExtensionContext) -> [any WKWebExtensionTab] { tabs }

    func activeTab(for context: WKWebExtensionContext) -> (any WKWebExtensionTab)? {
        guard let anchor else { return nil }
        let selected = anchor.tabGroup?.selectedWindow ?? anchor
        return tabs.first { $0.window === selected }
    }

    func isPrivate(for context: WKWebExtensionContext) -> Bool { session.isPrivate }
}

@available(macOS 15.4, *)
extension BrowserWindowController: WKWebExtensionTab {
    func window(for context: WKWebExtensionContext) -> (any WKWebExtensionWindow)? {
        session.extensionWindow(for: window)
    }

    func webView(for context: WKWebExtensionContext) -> WKWebView? {
        guard webView.configuration.webExtensionController === context.webExtensionController else { return nil }
        return webView
    }

    func activate(for context: WKWebExtensionContext, completionHandler: @escaping (Error?) -> Void) {
        window.makeKeyAndOrderFront(nil)
        completionHandler(nil)
    }

    func close(for context: WKWebExtensionContext, completionHandler: @escaping (Error?) -> Void) {
        window.performClose(nil)
        completionHandler(nil)
    }
}

enum StartupTabShortcutError: LocalizedError, Equatable {
    case profileNotFound
    case saveFailed(String)

    var errorDescription: String? {
        switch self {
        case .profileNotFound:
            return L10n.text("该环境配置已不存在，无法添加到启动页签。")
        case .saveFailed(let detail):
            return L10n.text("无法保存启动页签：%@", detail)
        }
    }
}
