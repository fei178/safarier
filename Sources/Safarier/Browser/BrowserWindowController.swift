import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers
import WebKit
import SafarierCore
import SafarierWebKit

/// 一个标签页。用 macOS 原生窗口标签（每个标签是一个 NSWindow），所以 ⌘T、拖出成新窗口、合并窗口、
/// 标签概览都是系统现成的；只有一个标签时不显示标签栏，和 Safari 的「分离」布局一样。
@MainActor
final class BrowserWindowController: NSObject, NSWindowDelegate, NSToolbarDelegate, NSToolbarItemValidation,
    NSMenuItemValidation, NSSharingServicePickerToolbarItemDelegate, WKNavigationDelegate, WKUIDelegate, BrowserActions {
    /// 单标签窗口布局前的估计值，实际装饰由初次布局决定。
    static let chromeHeight: CGFloat = 52
    /// Safari 的缩放档位。
    private static let zoomLevels: [CGFloat] = [0.5, 0.75, 0.85, 1, 1.15, 1.25, 1.5, 1.75, 2, 2.5, 3]

    unowned let session: BrowserSession
    let window: NSWindow
    let webView: BrowserWebView
    /// 网页打开的视图（window.open、target=_blank、右键新标签 / 新窗口）：由 WebKit 载入，不显示起始页、不抢地址栏焦点。
    let isPopup: Bool
    var report: PrivacyCapabilityReport
    private(set) var viewportFit: BrowserSession.ViewportFit?
    private(set) var pixelRatio: DeviceSimulation.Verification?
    private var deviceSimulation: DeviceSimulation?
    private var pixelRatioUpdatePending = false
    private let addressBar: AddressBar
    private let findBar = FindBar()
    private let startPage: StartPageView
    private var profilePage: NSView?
    private let content = NSStackView()
    /// webView 的父视图；停靠的网页检查器也放在这里。
    let pageArea = NSView()
    private var observations: [NSKeyValueObservation] = []
    private var downloadsPopover: NSPopover?
    private var privacyReportPopover: NSPopover?
    private(set) var loginPopover: NSPopover?
    private var loginTask: Task<Void, Never>?
    private var pendingAutoLogin = false
    private let extensions: BrowserExtensions
    private var extensionButtons: AnyCancellable?
    private var extensionsPopover: NSPopover?
    private var extensionPopup: NSPopover?
    /// 当前显示的是我们自己的出错页时，记下原本要打开的网址（重新载入时重试它）。
    private(set) var failedURL: URL?
    /// 主框架这次导航要去的网址（导航决策时记下，服务器重定向后更新，提交后清空）。
    /// 没提交的导航失败时 webView.url 还是之前那个正常显示的页面，出错页要挂在这个网址上。
    private(set) var pendingNavigationURL: URL?
    /// 最近一次提交的网址：用来分辨重定向后 webView.url 是新地址还是旧页面。
    private var committedURL: URL?
    /// 正在载入我们自己的出错页：这次载入再失败就不再生成出错页，避免来回循环。
    private(set) var isLoadingErrorPage = false
    /// 新标签 / 新窗口要在成为 key window 之后再把焦点放进地址栏，早了会被系统重置。
    private(set) var wantsAddressFocus = false
    /// ⇧⌘H 回到起始页（环境没设起始网址时）：载入 about:blank 并显示起始页，直到导航到别的网址。
    private var showingHome = false
    /// 在起始页上打开网页检查器时自动隐藏起始页（否则停靠在 webView 内的检查器会被起始页盖住）。
    private var inspectorDismissedStartPage = false
    /// 脱敏的导航诊断（「开发 → 拷贝环境诊断摘要」用）。只有状态码、次数和错误码，不记网址、Cookie、账号。
    private(set) var navigationDiagnostics = NavigationDiagnostics()
    /// ⌘Y 的历史记录视图，第一次显示时才建。
    private(set) var historyPage: HistoryPageView?
    /// 当前标签正显示历史记录（盖在网页上，下面的网页保留）。
    private(set) var showingHistory = false
    /// 正在显示的关闭确认 / 清除历史确认 / 添加启动页签表单（测试用）。
    private(set) var closeConfirmation: NSAlert?
    private(set) var clearHistoryConfirmation: NSAlert?
    private(set) var addStartupTabSheet: AddStartupTabSheetController?
    private(set) var startupTabToast: StartupTabToastView?
    private var toastDismissWorkItem: DispatchWorkItem?

    struct NavigationDiagnostics: Equatable {
        /// 最近一次主框架响应的 HTTP 状态码；新导航开始时清空，非 HTTP 响应（about:、出错页）没有。
        var lastMainFrameStatusCode: Int?
        /// 当前（最近一次）主框架导航经历的服务器重定向次数。
        var redirectCount = 0
        /// 最近一次显示了出错页的加载错误。
        var lastErrorDomain: String?
        var lastErrorCode: Int?
    }

    private enum Item {
        static let profile = NSToolbarItem.Identifier("profile")
        static let back = NSToolbarItem.Identifier("back")
        static let forward = NSToolbarItem.Identifier("forward")
        static let privacyReport = NSToolbarItem.Identifier("privacyReport")
        static let address = NSToolbarItem.Identifier("address")
        static let logins = NSToolbarItem.Identifier("logins")
        static let extensions = NSToolbarItem.Identifier("extensions")
        static let share = NSToolbarItem.Identifier("share")
        static let downloads = NSToolbarItem.Identifier("downloads")
        static let newTab = NSToolbarItem.Identifier("newTab")
        static let tabOverview = NSToolbarItem.Identifier("tabOverview")
    }

    init(session: BrowserSession, webView: BrowserWebView, contentSize: NSSize, isPopup: Bool = false) {
        self.session = session
        self.webView = webView
        self.isPopup = isPopup
        self.report = session.report
        // 同一环境的标签共享本次启动的扩展列表和重试状态。
        extensions = session.openControllers.first?.extensions ?? BrowserExtensions(
            runtime: session.extensionRuntime, runtimeDetail: session.report[.webExtensions].detail, workspace: session.workspace
        )
        addressBar = AddressBar(isPrivate: session.isPrivate)
        startPage = StartPageView(profile: session.profile, accent: session.accent, details: session.startPageDetails)
        window = NSWindow(
            contentRect: NSRect(origin: .zero, size: contentSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        super.init()
        buildWindow(contentSize: contentSize)
        observe()
    }

    // MARK: - 布局

    private func buildWindow(contentSize: NSSize) {
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.titleVisibility = .hidden
        window.toolbarStyle = .unified
        window.tabbingIdentifier = "safarier.\(session.profile.id.uuidString)"
        window.tabbingMode = .automatic
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.title = L10n.text("起始页面")
        window.minSize = NSSize(width: 500, height: 300)

        let toolbar = NSToolbar(identifier: "SafarierBrowserToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        toolbar.centeredItemIdentifiers = [Item.address]
        window.toolbar = toolbar
        // 站点权限与图标可见性无关。运行中只有卸载和替换会移除本次启动的包。
        extensionButtons = extensions.$records.removeDuplicates().dropFirst().sink { [weak toolbar] records in
            guard let toolbar else { return }
            let remaining = Set(records.map(\.toolbarID))
            for (index, item) in toolbar.items.enumerated().reversed()
                where item.action == #selector(BrowserWindowController.showToolbarExtension(_:)) && !remaining.contains(item.itemIdentifier) {
                toolbar.removeItem(at: index)
            }
        }

        webView.navigationDelegate = self
        webView.uiDelegate = self

        findBar.isHidden = true
        findBar.onFind = { [weak self] text, backwards in self?.find(text, backwards: backwards) }
        findBar.onClose = { [weak self] in self?.hideFind() }

        webView.onSearchWeb = { [weak self] url in
            guard let self else { return }
            self.session.openTab(in: self, url: url)
        }

        addressBar.onSubmit = { [weak self] text in self?.navigate(to: text) }
        addressBar.onReload = { [weak self] in self?.reloadPage(nil) }
        addressBar.onStop = { [weak self] in self?.webView.stopLoading() }
        // Esc 取消编辑：在打开的网页上时把焦点还给网页。
        addressBar.onCancel = { [weak self] in
            guard let self, self.displayURL != nil else { return }
            self.window.makeFirstResponder(self.webView)
        }

        // 网页放在普通容器里，按 autoresizing 铺满。WebKit 停靠网页检查器时把检查器视图加进 webView 的父视图，
        // 再自己分配两者的 frame；父视图要是 NSStackView，检查器视图画不出来（窗口里一片空白），关掉后也排不回去。
        webView.frame = pageArea.bounds
        webView.autoresizingMask = [.width, .height]
        pageArea.addSubview(webView)

        content.orientation = .vertical
        content.spacing = 0
        content.addArrangedSubview(findBar)
        content.addArrangedSubview(pageArea)
        for view in [findBar, pageArea] {
            view.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        }
        let container = NSView(frame: NSRect(origin: .zero, size: contentSize))
        content.translatesAutoresizingMaskIntoConstraints = false
        startPage.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(content)
        container.addSubview(startPage)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            content.topAnchor.constraint(equalTo: container.topAnchor),
            content.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            startPage.leadingAnchor.constraint(equalTo: webView.leadingAnchor),
            startPage.trailingAnchor.constraint(equalTo: webView.trailingAnchor),
            startPage.topAnchor.constraint(equalTo: webView.topAnchor),
            startPage.bottomAnchor.constraint(equalTo: webView.bottomAnchor),
        ])
        window.contentView = container
        window.setContentSize(contentSize)
    }

    /// 只在独立窗口首次布局后校正一次。此后标签栏、全屏和手动调整都以用户的窗口为准。
    func fitInitialViewport(to model: MacDeviceModel, host: CGSize? = nil) {
        window.layoutIfNeeded()
        let viewport = webView.bounds.size
        let chrome = CGSize(width: window.frame.width - viewport.width, height: window.frame.height - viewport.height)
        let size: CGSize
        if isPopup {
            // window.open 的宽高是独立请求，不按机型推荐视口等比缩放，也不记作普通窗口降级。
            let host = host ?? DeviceSimulation.hostVisibleFrame.size
            let available = model.availableSize
            size = CGSize(width: min(viewport.width, min(host.width, available.width) - chrome.width),
                          height: min(viewport.height, min(host.height, available.height) - chrome.height))
        } else {
            let fit = BrowserSession.ViewportFit.estimated(for: model, host: host, chrome: chrome)
            viewportFit = fit
            size = fit.actual
        }
        if size != viewport {
            window.setContentSize(size)
            window.layoutIfNeeded()
        }
    }

    func startDeviceSimulation(_ simulation: DeviceSimulation) {
        deviceSimulation = simulation
        updatePixelRatio(simulation)
        NotificationCenter.default.addObserver(self, selector: #selector(screenParametersChanged(_:)),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    private func updatePixelRatio(_ simulation: DeviceSimulation) {
        let result = simulation.applyWithEvidence(to: webView)
        pixelRatio = result
        recordDeviceState(result.state, fit: viewportFit)
    }

    func recordDeviceState(_ state: CapabilityState, fit: BrowserSession.ViewportFit?) {
        viewportFit = fit
        report.set(BrowserSession.deviceModelState(simulation: state, fit: fit) ?? state, for: .deviceModel)
    }

    private func observe() {
        observations = [
            webView.observe(\.url, options: [.old, .new]) { [weak self] _, change in MainActor.assumeIsolated {
                guard let self else { return }
                // 同站分步登录可只切换路由，不触发下一次 didFinish。
                if let previous = change.oldValue ?? nil, previous != self.webView.url,
                   let host = self.loginHost, ProfilePlatformAccount.loginHost(previous) == host {
                    self.loginTask?.cancel()
                    self.loginPopover?.close()
                    self.pendingAutoLogin = true
                }
                self.updateState()
            } },
            webView.observe(\.title, options: [.new]) { [weak self] _, _ in MainActor.assumeIsolated { self?.titleChanged() } },
            webView.observe(\.isLoading, options: [.new]) { [weak self] _, _ in MainActor.assumeIsolated { self?.updateState() } },
            webView.observe(\.estimatedProgress, options: [.new]) { [weak self] _, _ in MainActor.assumeIsolated { self?.updateState() } },
            webView.observe(\.hasOnlySecureContent, options: [.new]) { [weak self] _, _ in MainActor.assumeIsolated { self?.updateState() } },
            webView.observe(\.canGoBack, options: [.new]) { [weak self] _, _ in MainActor.assumeIsolated { self?.window.toolbar?.validateVisibleItems() } },
            webView.observe(\.canGoForward, options: [.new]) { [weak self] _, _ in MainActor.assumeIsolated { self?.window.toolbar?.validateVisibleItems() } },
        ]
    }

    /// 起始页是不是正显示着（测试和诊断用）。
    var isShowingStartPage: Bool { !startPage.isHidden }
    var isShowingProfileInfo: Bool { profilePage?.isHidden == false }

    /// 账号资料只存在于本地视图，不给网页、扩展或浏览历史提供可访问的地址。
    func showProfileInfo(_ info: ProfileStartInfo) {
        let page = NSHostingView(rootView: ProfileStartPage(info: info, credentials: session.loginCredentials, userAgent: WebViewSPI.userAgent(of: webView),
            applicationName: webView.configuration.applicationNameForUserAgent) { [weak self] url in
            guard let self else { return }
            self.session.openTab(in: self, url: url)
        })
        page.sizingOptions = []
        page.translatesAutoresizingMaskIntoConstraints = false
        window.contentView?.addSubview(page)
        NSLayoutConstraint.activate([
            page.leadingAnchor.constraint(equalTo: webView.leadingAnchor),
            page.trailingAnchor.constraint(equalTo: webView.trailingAnchor),
            page.topAnchor.constraint(equalTo: webView.topAnchor),
            page.bottomAnchor.constraint(equalTo: webView.bottomAnchor),
        ])
        profilePage = page
        wantsAddressFocus = false
        updateState()
    }

    /// 地址栏、标题、菜单用的当前网址：起始页（新标签或 ⇧⌘H）和历史记录视图时为 nil。
    var displayURL: URL? {
        showingHome || showingHistory ? nil : webView.url
    }

    /// 还是没打开过网页的空白起始页（恢复上次会话时第一个网址直接开在这里）。
    var isBlankStartPage: Bool {
        isShowingStartPage && !showingHistory && !webView.isLoading && failedURL == nil
    }

    /// 环境关闭时要记下、下次恢复的网址：出错页记原本要打开的网址；起始页、about: 等不算。
    var sessionURL: URL? {
        (failedURL ?? webView.url).flatMap { BrowsingHistoryStore.isRecordable($0) ? $0 : nil }
    }

    func updateState() {
        // 后退 / 前进回到 ⇧⌘H 留下的 about:blank 时也显示起始页；网页打开的空白弹窗（isPopup）或已打开检查器的空白页不算。
        if let url = webView.url {
            if url.absoluteString != "about:blank" { inspectorDismissedStartPage = false }
            showingHome = !isPopup && !inspectorDismissedStartPage && url.absoluteString == "about:blank"
        }
        let url = displayURL
        if profilePage != nil, webView.isLoading || webView.url != nil {
            profilePage?.removeFromSuperview()
            profilePage = nil
        }
        profilePage?.isHidden = showingHistory
        startPage.isHidden = profilePage != nil || showingHistory || isPopup || inspectorDismissedStartPage || url != nil || (webView.isLoading && !showingHome)
        addressBar.update(url: url, isLoading: webView.isLoading && !showingHome, progress: webView.estimatedProgress, secure: webView.hasOnlySecureContent)
        updateTitle()
        autofillWhenReady()
    }

    /// 标签上显示网页标题；没有标题时显示域名，和 Safari 一样。
    private func updateTitle() {
        if isShowingProfileInfo || isShowingStartPage || showingHistory {
            if window.tab.accessoryView == nil { window.tab.accessoryView = ProfileBadge.icon(size: 18) }
        } else if window.tab.accessoryView != nil {
            window.tab.accessoryView = nil
        }
        if showingHistory {
            window.title = L10n.text("历史记录")
        } else if isShowingProfileInfo {
            window.title = L10n.text("环境信息")
        } else if showingHome {
            window.title = L10n.text("起始页面")
        } else if let title = webView.title, !title.isEmpty {
            window.title = title
        } else if let host = webView.url?.host {
            window.title = host
        } else {
            window.title = webView.url == nil ? L10n.text("起始页面") : (webView.url?.absoluteString ?? "")
        }
    }

    // MARK: - 打开网页

    func load(_ url: URL?) {
        if let url {
            webView.load(URLRequest(url: url))
        } else {
            updateState()
            wantsAddressFocus = true
            if window.isKeyWindow { focusAddressIfWanted() }
        }
    }

    /// 网页改了标题（单页应用常在载入完之后才改）：历史记录跟着更新。
    private func titleChanged() {
        updateTitle()
        if failedURL == nil, let url = webView.url, let title = webView.title { session.history.updateTitle(title, for: url) }
    }

    private func navigate(to text: String) {
        guard let url = AddressInput.url(for: text) else { return }
        open(url)
    }

    /// 在这个标签里打开网址（历史记录、恢复上次会话用）。
    func openURL(_ url: URL) { open(url) }

    private func open(_ url: URL) {
        hideHistory()
        failedURL = nil
        showingHome = false
        webView.load(URLRequest(url: url))
        window.makeFirstResponder(webView)
    }

    private func find(_ text: String, backwards: Bool) {
        let configuration = WKFindConfiguration()
        configuration.backwards = backwards
        configuration.caseSensitive = false
        configuration.wraps = true
        webView.find(text, configuration: configuration) { [weak self] result in
            self?.findBar.show(found: result.matchFound)
        }
    }

    private func hideFind() {
        findBar.isHidden = true
        window.makeFirstResponder(webView)
    }

    func downloadsChanged() {
        guard let toolbar = window.toolbar else { return }
        if !toolbar.items.contains(where: { $0.itemIdentifier == Item.downloads }),
           let index = toolbar.items.firstIndex(where: { $0.itemIdentifier == Item.newTab }) {
            toolbar.insertItem(withItemIdentifier: Item.downloads, at: index)
        }
        if let popover = downloadsPopover, popover.isShown {
            popover.contentViewController = session.downloads.makePopoverContent()
        }
    }

    // MARK: - 菜单 / 工具栏动作

    /// 同一窗口里的标签，按标签栏顺序。
    var tabs: [NSWindow] { window.tabGroup?.windows ?? [window] }

    @objc func newWindow(_ sender: Any?) { session.openWindow(url: nil) }
    @objc func newTab(_ sender: Any?) { session.openTab(in: self, url: nil) }
    /// 标签栏右侧的 "+"。
    @objc func newWindowForTab(_ sender: Any?) { session.openTab(in: self, url: nil) }
    @objc func reopenClosedTab(_ sender: Any?) { session.reopenClosedTab(in: self) }
    @objc func focusLocation(_ sender: Any?) { addressBar.focus() }
    @objc func closeTab(_ sender: Any?) { window.performClose(sender) }
    /// ⌥⌘W：关掉同一窗口里的其它标签。
    @objc func closeOtherTabs(_ sender: Any?) {
        for tab in tabs where tab !== window { tab.performClose(sender) }
    }
    /// ⇧⌘W：关掉整个窗口（所有标签），需要时先确认。
    @objc func closeWindow(_ sender: Any?) { requestCloseWindow() }

    /// 这次关闭是不是用户用鼠标点了窗口左上角的红叉（而不是 ⌘W、标签栏上的 ×、标签的右键菜单）。
    /// 红叉、⌘W 和 performClose 在 AppKit 里走的是同一个动作，只能看触发它的事件落在哪里。
    static func isCloseButtonClick(_ event: NSEvent?, in window: NSWindow) -> Bool {
        guard let event, event.type == .leftMouseUp || event.type == .leftMouseDown, event.windowNumber == window.windowNumber,
              let button = window.standardWindowButton(.closeButton), let superview = button.superview, !button.isHidden else { return false }
        return button.frame.contains(superview.convert(event.locationInWindow, from: nil))
    }

    /// 窗口里的标签控制器，按标签顺序。
    private var tabControllers: [BrowserWindowController] {
        tabs.compactMap { tab in session.openControllers.first { $0.window === tab } }
    }

    /// 环境的标签是不是全在这个窗口里：关掉它就关掉了整个环境。
    private var closingWindowEndsEnvironment: Bool {
        let mine = Set(tabs.map(ObjectIdentifier.init))
        return session.openControllers.allSatisfy { mine.contains(ObjectIdentifier($0.window)) }
    }

    /// 红叉、⇧⌘W：像 Safari 一样关掉整个窗口。按 `shouldConfirmBeforeClose` 需要时先在窗口上弹确认。
    func requestCloseWindow() {
        guard window.attachedSheet == nil else { return NSSound.beep() }
        let group = tabControllers
        let endsEnvironment = closingWindowEndsEnvironment
        let browsing = group.contains { $0.displayURL != nil }
        guard BrowserSession.shouldConfirmBeforeClose(enabled: session.confirmsBeforeClose, tabCount: group.count,
                                                      browsingPage: browsing, closesEnvironment: endsEnvironment) else {
            return closeAllTabs(savingSession: endsEnvironment)
        }
        presentCloseConfirmation(tabCount: group.count, closesEnvironment: endsEnvironment) { [weak self] confirmed in
            if confirmed { self?.closeAllTabs(savingSession: endsEnvironment) }
        }
    }

    /// 直接关掉窗口里的所有标签（不再经过 windowShouldClose）。关掉的是环境的最后一个窗口时先记下上次会话。
    private func closeAllTabs(savingSession: Bool) {
        if savingSession { session.saveLastSession(session.openTabURLs) }
        for tab in tabs where tab !== window { tab.close() }
        window.close()
    }

    /// 在这个窗口上弹关闭确认（sheet）。`completion` 收到用户是不是选了「关闭」。
    func presentCloseConfirmation(tabCount: Int, closesEnvironment: Bool, completion: @escaping (Bool) -> Void) {
        let alert = session.makeCloseConfirmationAlert(tabCount: tabCount, closesEnvironment: closesEnvironment)
        closeConfirmation = alert
        if window.isMiniaturized { window.deminiaturize(nil) }
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            self.closeConfirmation = nil
            completion(self.session.acceptCloseConfirmation(alert, response: response))
        }
    }

    /// ⌘S：把当前页面（DOM）存成 .html。
    @objc func savePageAs(_ sender: Any?) {
        guard let url = displayURL else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.html]
        panel.nameFieldStringValue = Self.fileName(title: webView.title, url: url, extension: "html")
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let destination = panel.url, let self else { return }
            self.webView.documentHTML { [weak self] html in
                guard let html else { return NSSound.beep() }
                do { try Data(html.utf8).write(to: destination, options: .atomic) } catch { self?.presentError(error) }
            }
        }
    }

    /// 导出为 PDF…：整页（不只是可见区域）。
    @objc func exportPDF(_ sender: Any?) {
        guard let url = displayURL else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.nameFieldStringValue = Self.fileName(title: webView.title, url: url, extension: "pdf")
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let destination = panel.url, let self else { return }
            self.webView.createPDF { [weak self] result in
                do { try result.get().write(to: destination, options: .atomic) } catch { self?.presentError(error) }
            }
        }
    }

    /// 网页标题（没有就用域名）做文件名，去掉文件名里不能用的字符。
    static func fileName(title: String?, url: URL, extension ext: String) -> String {
        let base = (title?.isEmpty == false ? title! : (url.host ?? L10n.text("页面")))
            .components(separatedBy: CharacterSet(charactersIn: "/:\\")).joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(base.isEmpty ? L10n.text("页面") : String(base.prefix(120))).\(ext)"
    }

    private func presentError(_ error: Error) {
        NSAlert(error: error).beginSheetModal(for: window)
    }

    @objc func printPage(_ sender: Any?) {
        let operation = webView.printOperation(with: NSPrintInfo.shared)
        operation.view?.frame = webView.bounds
        operation.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
    }

    // MARK: - 账号与密码

    var loginHost: String? {
        guard !isShowingProfileInfo, failedURL == nil, pendingNavigationURL == nil, !isLoadingErrorPage, !webView.isLoading,
              webView.hasOnlySecureContent, let host = ProfilePlatformAccount.loginHost(displayURL),
              host == ProfilePlatformAccount.loginHost(committedURL) else { return nil }
        return host
    }

    private func updateLoginIndicator() {
        guard let item = window.toolbar?.items.first(where: { $0.itemIdentifier == Item.logins }) else { return }
        let hasLogin = loginHost.map { host in session.profile.accounts.contains { $0.matchesLoginHost(host) } } ?? false
        item.image = NSImage(systemSymbolName: hasLogin ? "key.fill" : "key", accessibilityDescription: item.label)
        item.toolTip = hasLogin ? L10n.text("自动填充账号与密码") + " (⇧⌘L)" : item.label
    }

    /// 每个登录步骤只尝试一次；后台标签等用户切过来再处理。
    private func autofillWhenReady() {
        guard pendingAutoLogin, window.isKeyWindow, let host = loginHost else { return }
        pendingAutoLogin = false
        guard !isPopup else { return }
        loginTask = Task { [weak self] in
            guard let self else { return }
            do {
                // 管理器可在环境启动后添加、补全账号。先读最新引用，再判断是否需要检查表单。
                let accounts = try self.session.websiteLogins(for: host)
                self.updateLoginIndicator()
                guard !accounts.isEmpty else { return }
                let form = WebsiteLoginForm(host: host)
                // 异步渲染的表单可能晚于 didFinish，短暂等待，不给页面安装常驻监听器。
                for delay in [0, 250, 750, 1500] {
                    if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
                    guard self.window.isKeyWindow, self.loginHost == host, self.loginPopover == nil,
                          self.window.attachedSheet == nil, !(self.window.firstResponder is NSText) else { return }
                    let hasLoginForm = try await form.isPresent(in: self.webView)
                    if !hasLoginForm {
                        guard accounts.contains(where: { $0.twoFactorReference != nil }),
                              try await form.requestsVerificationCode(in: self.webView) else { continue }
                    }
                    try Task.checkCancellation()
                    guard self.window.isKeyWindow, self.loginHost == host, self.loginPopover == nil else { return }
                    let logins = accounts.filter { !$0.username.isEmpty || $0.hasPassword }
                    if !hasLoginForm { self.showWebsiteLogins(quickFill: false, verification: true) }
                    else if logins.count > 1 { self.showWebsiteLogins(quickFill: false) }
                    else if let account = logins.first {
                        try await self.fillLogin(account, host: host, automatic: form)
                    }
                    return
                }
            } catch RepositoryError.notFound { return }
            catch is SPICallFailure {
                self.window.toolbar?.items.first { $0.itemIdentifier == Item.logins }?.toolTip = L10n.text("此系统不支持打开网页时自动填充，请点钥匙选择账号。")
            } catch {
                guard !Task.isCancelled, !(error is WebsiteLoginError) else { return }
                self.presentStartupTabToast(message: DisplayText.describe(error), undoToken: nil, duration: 3)
            }
        }
    }

    @objc func autofillLogin(_ sender: Any?) { showWebsiteLogins(quickFill: true) }
    @objc private func showWebsiteLogins(_ sender: Any?) { showWebsiteLogins(quickFill: false) }

    private func showWebsiteLogins(quickFill: Bool, verification: Bool = false) {
        pendingAutoLogin = false
        loginTask?.cancel()
        if let loginPopover, loginPopover.isShown { loginPopover.close(); return }
        guard let host = loginHost else {
            presentStartupTabToast(message: L10n.text("请在加载完成的安全 HTTPS 网页上使用账号与密码。"), undoToken: nil, duration: 3)
            return
        }
        let logins: [ProfilePlatformAccount]
        do { logins = try session.websiteLogins(for: host).filter { !verification || $0.twoFactorReference != nil } }
        catch { presentStartupTabToast(message: DisplayText.describe(error), undoToken: nil, duration: 3); return }
        if verification && logins.isEmpty { return }
        updateLoginIndicator()
        if quickFill, logins.count == 1, let login = logins.first, !login.username.isEmpty {
            startLoginFill(login, host: host)
            return
        }

        let popover = NSPopover()
        popover.animates = false
        let view = WebsiteLoginsPopover(host: host, profileName: session.profile.name, logins: logins,
                                        verification: verification, credentials: session.loginCredentials) { [weak self] login in
            self?.startLoginFill(login, host: host)
        } save: { [weak self] draft, original, fill in
            guard let self, self.loginHost == host else { throw WebsiteLoginError.changed }
            let saved = try self.session.saveWebsiteLogin(draft, replacing: original, host: host)
            self.updateLoginIndicator()
            self.presentStartupTabToast(message: L10n.text("已保存到当前环境的账号平台。"), undoToken: nil, duration: 2)
            if fill { self.startLoginFill(saved, host: host) }
            else { self.loginPopover?.close() }
        }
        let content = NSHostingController(rootView: view.onGeometryChange(for: CGSize.self, of: { $0.size }) { [weak popover] size in
            popover?.contentSize = size
        })
        popover.contentViewController = content
        popover.contentSize = content.view.fittingSize
        loginPopover = popover
        NotificationCenter.default.addObserver(self, selector: #selector(loginPopoverClosed(_:)),
                                               name: NSPopover.didCloseNotification, object: popover)
        showToolbarPopover(popover, at: Item.logins)
    }

    @objc private func loginPopoverClosed(_ notification: Notification) {
        NotificationCenter.default.removeObserver(self, name: NSPopover.didCloseNotification, object: notification.object)
        loginPopover = nil
    }

    private func startLoginFill(_ account: ProfilePlatformAccount, host: String) {
        loginPopover?.close()
        loginTask?.cancel()
        loginTask = Task { [weak self] in
            guard let self else { return }
            do { try await self.fillLogin(account, host: host) }
            catch {
                if !Task.isCancelled { self.presentStartupTabToast(message: DisplayText.describe(error), undoToken: nil, duration: 3) }
            }
        }
    }

    func fillLogin(_ account: ProfilePlatformAccount, host: String, automatic: WebsiteLoginForm? = nil) async throws {
        func verifyPage() throws {
            try Task.checkCancellation()
            guard window.isKeyWindow, window.attachedSheet == nil, loginHost == host else { throw WebsiteLoginError.changed }
        }
        func target() async throws -> BrowserWebView.LoginField {
            let field: BrowserWebView.LoginField?
            if let automatic { field = try await automatic.focusedField(in: webView) }
            else { field = await webView.loginField(on: host) }
            try verifyPage()
            guard window.firstResponder === webView, let field else { throw WebsiteLoginError.focus }
            return field
        }

        func insert(_ value: String, into field: BrowserWebView.LoginField) async throws {
            webView.selectAll(nil)
            // 手动选择可替换原值，自动填充不得覆盖已有输入。只判断选区长度，不读取内容。
            if automatic != nil, try await !WebViewSPI.hasEmptySelection(in: webView) { throw WebsiteLoginError.focus }
            guard try await target() == field else { throw WebsiteLoginError.focus }
            webView.insertText(value)
        }

        try verifyPage()
        guard try session.websiteLogins(for: host).contains(account) else { throw WebsiteLoginError.changed }
        window.makeFirstResponder(webView)
        // 登录框前或两个输入框之间可能夹着帮助链接、显示密码按钮。只跳过非输入控件。
        func nextField() async throws -> BrowserWebView.LoginField {
            for _ in 0..<6 {
                webView.advanceLoginField()
                let field = try await target()
                if field != .navigation { return field }
            }
            throw WebsiteLoginError.focus
        }
        var field = try await target()
        if field == .page || field == .navigation { field = try await nextField() }
        if field == .username || field == .pair {
            guard !account.username.isEmpty else { throw WebsiteLoginError.focus }
            try await insert(account.username, into: field)
            guard field == .pair, account.hasPassword else { return }
            field = try await target()
            if field == .pair || field == .navigation { field = try await nextField() }
        }
        guard field == .password else { throw WebsiteLoginError.focus }
        let password = try await account.resolvedPassword(in: session.loginCredentials)
        // 凭据读取结束时可能已经切换标签、修改账号或跳转。仅向仍聚焦的登录密码框输入。
        try verifyPage()
        guard try session.websiteLogins(for: host).contains(account), try await target() == .password else { throw WebsiteLoginError.changed }
        try await insert(password, into: .password)
    }

    @objc func showExtensions(_ sender: Any?) {
        if let popover = extensionsPopover, popover.isShown {
            popover.close()
            return
        }
        extensionPopup?.close()
        extensions.refresh()
        presentExtensionList()
    }

    private func presentExtensionList() {
        let popover = NSPopover()
        let view = ExtensionsPopover(
            model: extensions, profileName: session.profile.name,
            openManager: { [weak self] in
                self?.extensionsPopover?.close()
                self?.session.openManager(nil)
            },
            open: { [weak self] record in self?.openExtension(record) }
        )
        // 错误说明在弹出后还会改变高度，不能固定在初次打开的尺寸。
        let content = NSHostingController(rootView: view.onGeometryChange(for: CGSize.self, of: { $0.size }) { [weak popover] size in
            popover?.contentSize = size
        })
        popover.contentViewController = content
        popover.contentSize = content.view.fittingSize
        extensionsPopover = popover
        showToolbarPopover(popover, at: Item.extensions)
    }

    @objc private func showToolbarExtension(_ sender: NSToolbarItem) {
        guard let record = extensions.records.first(where: { $0.toolbarID == sender.itemIdentifier }) else { return }
        extensionPopup?.close()
        openExtension(record, from: sender)
    }

    private func openExtension(_ record: SafarierExtensionRecord, from item: NSToolbarItem? = nil) {
        guard extensionPopup == nil else { return }
        guard let popup = extensions.popup(for: record) else {
            if item != nil, extensionsPopover?.isShown != true { presentExtensionList() }
            return
        }
        extensionsPopover?.close()
        extensionPopup = popup
        // 保留 WebKit 的代理；等原生弹窗真正关闭后再释放它。
        NotificationCenter.default.addObserver(self, selector: #selector(extensionPopupClosed(_:)),
                                               name: NSPopover.didCloseNotification, object: popup)
        showToolbarPopover(popup, at: item?.itemIdentifier ?? Item.extensions)
    }

    @objc private func extensionPopupClosed(_ notification: Notification) {
        NotificationCenter.default.removeObserver(self, name: NSPopover.didCloseNotification, object: notification.object)
        extensionPopup = nil
    }

    private func showToolbarPopover(_ popover: NSPopover, at identifier: NSToolbarItem.Identifier) {
        popover.behavior = .transient
        if let item = window.toolbar?.items.first(where: { $0.itemIdentifier == identifier }), item.isVisible {
            popover.show(relativeTo: item)
        } else {
            popover.show(relativeTo: addressBar.bounds, of: addressBar, preferredEdge: .minY)
        }
    }

    @objc func showFind(_ sender: Any?) {
        findBar.isHidden = false
        window.makeFirstResponder(findBar.searchField)
    }
    @objc func findNextMatch(_ sender: Any?) { findBar.isHidden ? showFind(sender) : findBar.findNext() }
    @objc func findPreviousMatch(_ sender: Any?) { findBar.isHidden ? showFind(sender) : findBar.findPrevious() }
    /// ⌘E：用页面里选中的文字查找（也放进系统的查找剪贴板，和其它 App 共用）。
    @objc func useSelectionForFind(_ sender: Any?) {
        webView.selectedText { [weak self] text in
            guard let self, let text, !text.isEmpty else { return NSSound.beep() }
            let pasteboard = NSPasteboard(name: .find)
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
            self.findBar.searchField.stringValue = text
            self.findBar.isHidden = false
            self.find(text, backwards: false)
        }
    }
    @objc func stopLoading(_ sender: Any?) { webView.stopLoading() }
    @objc func reloadPage(_ sender: Any?) {
        hideHistory()
        if let failedURL {
            self.failedURL = nil
            webView.load(URLRequest(url: failedURL))
        } else {
            webView.reload()
        }
    }
    /// ⌥⌘R：不用缓存，从服务器重新载入。
    @objc func reloadFromOrigin(_ sender: Any?) {
        if let failedURL {
            self.failedURL = nil
            webView.load(URLRequest(url: failedURL, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData))
        } else {
            webView.reloadFromOrigin()
        }
    }
    /// ⌘0：页面缩放和文本缩放都回到 100%。
    @objc func actualSizePage(_ sender: Any?) {
        webView.pageZoom = 1
        WebViewSPI.setTextZoomFactor(1, on: webView)
    }
    @objc func zoomInPage(_ sender: Any?) {
        webView.pageZoom = Self.zoomLevels.first { $0 > webView.pageZoom + 0.001 } ?? webView.pageZoom
    }
    @objc func zoomOutPage(_ sender: Any?) {
        webView.pageZoom = Self.zoomLevels.last { $0 < webView.pageZoom - 0.001 } ?? webView.pageZoom
    }
    /// ⌥⌘+ / ⌥⌘-：只放大缩小文字（原生引擎桥接），档位和页面缩放一样。
    @objc func zoomTextIn(_ sender: Any?) { stepTextZoom(up: true) }
    @objc func zoomTextOut(_ sender: Any?) { stepTextZoom(up: false) }

    private func nextTextZoom(up: Bool) -> Double? {
        guard let current = WebViewSPI.textZoomFactor(of: webView) else { return nil }
        let levels = Self.zoomLevels.map(Double.init)
        return up ? levels.first { $0 > current + 0.001 } : levels.last { $0 < current - 0.001 }
    }

    private func stepTextZoom(up: Bool) {
        guard let next = nextTextZoom(up: up) else { return NSSound.beep() }
        WebViewSPI.setTextZoomFactor(next, on: webView)
    }

    @objc func goBack(_ sender: Any?) {
        hideHistory()
        failedURL = nil
        webView.goBack()
    }
    @objc func goForward(_ sender: Any?) {
        hideHistory()
        failedURL = nil
        webView.goForward()
    }
    /// ⌘D：弹出原生 Safari 风格下拉表单，把当前网页（或手动编辑的网址）加入本环境的启动页签。
    @objc func addStartupTab(_ sender: Any?) {
        guard window.attachedSheet == nil, addStartupTabSheet == nil else { return }
        let sheet = AddStartupTabSheetController(
            profileName: session.profile.name,
            initialURL: initialStartupTabURL,
            existingTabs: session.latestStartupTabs()
        )
        sheet.onSubmit = { [weak self] url, position, reenableTabID in
            guard let self else { return .failure(StartupTabShortcutError.profileNotFound) }
            do {
                let result = try self.session.addOrReenableStartupTab(
                    url: url,
                    position: position,
                    reenableTabID: reenableTabID
                )
                return .success(result)
            } catch {
                return .failure(error)
            }
        }
        sheet.onFinished = { [weak self] result in
            guard let self else { return }
            self.addStartupTabSheet = nil
            if let result {
                self.showStartupTabToast(for: result)
            }
        }
        addStartupTabSheet = sheet
        sheet.present(attachedTo: window)
    }

    /// 供 ⌘D 表单预填的当前网页地址：优先有效 http/https 网址，空白起始页或历史记录视图返回 nil。
    var initialStartupTabURL: URL? {
        guard !showingHome, !showingHistory else { return nil }
        guard let candidate = failedURL ?? webView.url else { return nil }
        return AddressInput.webURL(for: candidate.absoluteString)
    }

    private func showStartupTabToast(for result: StartupTabSaveResult) {
        let message: String
        if result.wasReenabled {
            message = L10n.text("已重新启用启动页签")
        } else if result.setAsHome {
            message = L10n.text("已设为首页启动页签（共 %lld 项）", result.totalCount)
        } else {
            message = L10n.text("已添加到启动页签（共 %lld 项）", result.totalCount)
        }
        presentStartupTabToast(message: message, undoToken: result.undoToken, duration: 3.8)
    }

    private func presentStartupTabToast(message: String, undoToken: StartupTabUndoToken?, duration: TimeInterval) {
        guard let container = window.contentView else { return }
        toastDismissWorkItem?.cancel()
        toastDismissWorkItem = nil

        let toast: StartupTabToastView
        if let existing = startupTabToast {
            toast = existing
            // 确保复用的轻提示位于后加入的历史记录视图等覆盖层之上。
            container.addSubview(toast, positioned: .above, relativeTo: nil)
        } else {
            toast = StartupTabToastView(frame: .zero)
            toast.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(toast)
            NSLayoutConstraint.activate([
                toast.centerXAnchor.constraint(equalTo: container.centerXAnchor),
                toast.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -16),
            ])
            startupTabToast = toast
        }

        toast.configure(message: message, allowsUndo: undoToken != nil)
        toast.onUndo = undoToken.map { token in
            { [weak self] in
                guard let self else { return }
                do {
                    _ = try self.session.undoStartupTabChange(token)
                    self.presentStartupTabToast(message: L10n.text("已撤销更改"), undoToken: nil, duration: 1.8)
                } catch {
                    self.presentStartupTabToast(message: error.localizedDescription, undoToken: nil, duration: 2.5)
                }
            }
        }
        toast.isHidden = false
        toast.alphaValue = 1

        let work = DispatchWorkItem { [weak self] in
            self?.dismissStartupTabToast()
        }
        toastDismissWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    func dismissStartupTabToast() {
        toastDismissWorkItem?.cancel()
        toastDismissWorkItem = nil
        startupTabToast?.removeFromSuperview()
        startupTabToast = nil
    }

    /// ⇧⌘H：打开环境的起始网址；没设时回到起始页。
    @objc func goHome(_ sender: Any?) {
        hideHistory()
        if let start = session.homeURL {
            open(start)
        } else {
            failedURL = nil
            inspectorDismissedStartPage = false
            showingHome = true
            webView.load(URLRequest(url: URL(string: "about:blank")!))
            updateState()
        }
    }
    @objc func copyPageURL(_ sender: Any?) {
        guard let url = displayURL else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects([url as NSURL])
        pasteboard.setString(url.absoluteString, forType: .string)
    }
    @objc func toggleInspectable(_ sender: Any?) { session.toggleInspectable(sender) }

    // MARK: 历史记录

    /// ⌘Y：在当前标签显示历史记录，再按一次回到网页。
    @objc func showHistory(_ sender: Any?) {
        showingHistory ? hideHistory() : displayHistory()
    }

    func displayHistory() {
        let page = historyPage ?? makeHistoryPage()
        showingHistory = true
        page.reload()
        page.isHidden = false
        updateState()
        window.makeFirstResponder(page.searchField)
    }

    func hideHistory() {
        guard showingHistory else { return }
        showingHistory = false
        historyPage?.isHidden = true
        updateState()
        if displayURL != nil { window.makeFirstResponder(webView) }
    }

    /// 和起始页一样叠在网页上（跟着 webView 的边，停靠的网页检查器不会被盖住）。
    private func makeHistoryPage() -> HistoryPageView {
        let page = HistoryPageView(store: session.history, isPrivate: session.isPrivate)
        page.onOpenURL = { [weak self] url in self?.openURL(url) }
        page.onClearRequested = { [weak self] in self?.clearHistory(nil) }
        page.translatesAutoresizingMaskIntoConstraints = false
        page.isHidden = true
        window.contentView?.addSubview(page)
        NSLayoutConstraint.activate([
            page.leadingAnchor.constraint(equalTo: webView.leadingAnchor),
            page.trailingAnchor.constraint(equalTo: webView.trailingAnchor),
            page.topAnchor.constraint(equalTo: webView.topAnchor),
            page.bottomAnchor.constraint(equalTo: webView.bottomAnchor),
        ])
        historyPage = page
        return page
    }

    @objc func restoreLastSession(_ sender: Any?) { session.restoreLastSession(in: self) }

    /// 历史记录菜单底部的最近访问：在当前标签打开。
    @objc func openHistoryEntry(_ sender: Any?) {
        guard let url = (sender as? NSMenuItem)?.representedObject as? URL else { return }
        openURL(url)
    }

    /// 清除历史记录…：先在窗口上确认。
    @objc func clearHistory(_ sender: Any?) {
        guard window.attachedSheet == nil else { return NSSound.beep() }
        let alert = session.makeClearHistoryAlert()
        clearHistoryConfirmation = alert
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            self.clearHistoryConfirmation = nil
            if response == .alertFirstButtonReturn { self.session.history.clear() }
        }
    }

    @objc func toggleConfirmBeforeClose(_ sender: Any?) { session.toggleConfirmBeforeClose(sender) }

    // MARK: 开发

    /// ⌥⌘I / ⌥⌘C：打开网页检查器 / JavaScript 控制台（原生引擎桥接）。
    /// ⌥⌘I 和 Safari 一样是开关：检查器开着时关掉它，菜单项随之显示「关闭网页检查器」。
    @objc func showWebInspector(_ sender: Any?) {
        if WebViewSPI.isInspectorVisible(webView) { closeInspector() } else { openInspector(.show) }
    }
    @objc func showJavaScriptConsole(_ sender: Any?) { openInspector(.showConsole) }

    private func closeInspector() {
        if case .failure(let failure) = WebViewSPI.inspector(.close, on: webView) {
            FileHandle.standardError.write(Data("[inspector] close 失败：\(failure)\n".utf8))
            NSSound.beep()
            return
        }
        // 检查器是从起始页打开的：关掉后把起始页还回来。
        if inspectorDismissedStartPage && webView.url?.absoluteString == "about:blank" {
            inspectorDismissedStartPage = false
            updateState()
        }
    }

    private func openInspector(_ action: WebViewSPI.InspectorAction) {
        // inspectable 默认关闭：打开检查器时自动打开（所有标签一起），菜单里的勾选也跟着变。
        if !session.inspectable { session.setInspectable(true) }
        webView.isInspectable = true
        WebViewSPI.setDeveloperExtrasEnabled(true, on: webView.configuration.preferences)
        if isShowingStartPage {
            inspectorDismissedStartPage = true
            showingHome = false
            startPage.isHidden = true
            if webView.url == nil {
                webView.load(URLRequest(url: URL(string: "about:blank")!))
            }
        }
        if case .failure(let failure) = WebViewSPI.inspector(action, on: webView) {
            FileHandle.standardError.write(Data("[inspector] \(action.rawValue) 失败：\(failure)\n".utf8))
            NSSound.beep()
        }
    }

    /// 诊断摘要写到哪个剪贴板（测试换成私有剪贴板，不碰用户的系统剪贴板）。
    var diagnosticsPasteboard: NSPasteboard = .general

    /// ⌥⇧⌘D：把当前窗口的脱敏诊断摘要（JSON）拷到剪贴板，方便贴进问题报告。
    @objc func copyDiagnostics(_ sender: Any?) {
        let pasteboard = diagnosticsPasteboard
        pasteboard.clearContents()
        pasteboard.setString(sanitizedDiagnosticsSummary(), forType: .string)
    }

    /// ⌥⌘U：显示服务器发来的页面原文（取不到时退回当前 DOM）。
    @objc func showPageSource(_ sender: Any?) {
        guard let url = displayURL else { return }
        let title = webView.title?.isEmpty == false ? webView.title! : (url.host ?? url.absoluteString)
        let started = WebViewSPI.mainResourceData(of: webView) { [weak self] data in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.session.showSource(PageSourceWindowController.decode(data), title: title, url: url, relativeTo: self.window)
            } else {
                self.showSourceFromDOM(title: title, url: url)
            }
        }
        if case .failure = started { showSourceFromDOM(title: title, url: url) }
    }

    private func showSourceFromDOM(title: String, url: URL) {
        webView.documentHTML { [weak self] html in
            guard let self, let html else { return NSSound.beep() }
            self.session.showSource(html, title: title, url: url, relativeTo: self.window)
        }
    }

    // MARK: 窗口与标签

    @objc func cycleWindowsForward(_ sender: Any?) { session.cycleWindows(forward: true) }
    @objc func cycleWindowsBackward(_ sender: Any?) { session.cycleWindows(forward: false) }

    /// 复制标签页：在当前窗口新开一个标签，打开同一个网址。
    @objc func duplicateTab(_ sender: Any?) { session.openTab(in: self, url: displayURL) }

    /// ⌘1…⌘8 切到第 1…8 个标签，⌘9 切到最后一个（菜单项的 tag 是数字）。
    @objc func selectTabByNumber(_ sender: Any?) {
        guard let number = (sender as? NSMenuItem)?.tag else { return }
        selectTab(number: number)
    }

    func selectTab(number: Int) {
        let tabs = tabs
        guard let target = Self.tab(number: number, in: tabs) else { return }
        window.tabGroup?.selectedWindow = target
        target.makeKeyAndOrderFront(nil)
    }

    static func tab<T>(number: Int, in tabs: [T]) -> T? {
        if number >= 9 { return tabs.last }
        return number >= 1 && number <= tabs.count ? tabs[number - 1] : nil
    }

    @objc private func showTabOverview(_ sender: Any?) { window.toggleTabOverview(sender) }

    /// ⌥⌘L：显示 / 收起下载列表。
    @objc func toggleDownloads(_ sender: Any?) {
        if let popover = downloadsPopover, popover.isShown {
            popover.performClose(sender)
        } else {
            showDownloads(sender)
        }
    }

    @objc private func showDownloads(_ sender: Any?) {
        downloadsChanged()
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = session.downloads.makePopoverContent()
        if let view = sender as? NSView {
            popover.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
        } else if let item = window.toolbar?.items.first(where: { $0.itemIdentifier == Item.downloads }) {
            popover.show(relativeTo: item)
        } else {
            popover.show(relativeTo: addressBar.bounds, of: addressBar, preferredEdge: .minY)
        }
        downloadsPopover = popover
    }

    @objc func showPrivacyReport(_ sender: Any?) {
        if let popover = privacyReportPopover, popover.isShown {
            popover.performClose(sender)
            privacyReportPopover = nil
            return
        }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = PrivacyReportPopover.makeViewController(
            profile: session.profile,
            currentURL: displayURL,
            report: report,
            outboundDescription: session.outboundDescription
        )
        if let view = sender as? NSView {
            popover.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
        } else if let item = window.toolbar?.items.first(where: { $0.itemIdentifier == Item.privacyReport }) {
            popover.show(relativeTo: item)
        } else {
            popover.show(relativeTo: addressBar.bounds, of: addressBar, preferredEdge: .minY)
        }
        privacyReportPopover = popover
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(goBack(_:)): return webView.canGoBack && !arrowKeyWhileEditing(item)
        case #selector(goForward(_:)): return webView.canGoForward && !arrowKeyWhileEditing(item)
        case #selector(stopLoading(_:)): return webView.isLoading
        case #selector(actualSizePage(_:)): return webView.pageZoom != 1 || (WebViewSPI.textZoomFactor(of: webView) ?? 1) != 1
        case #selector(zoomInPage(_:)): return displayURL != nil && webView.pageZoom < (Self.zoomLevels.last ?? 3) - 0.001
        case #selector(zoomOutPage(_:)): return displayURL != nil && webView.pageZoom > (Self.zoomLevels.first ?? 0.5) + 0.001
        case #selector(zoomTextIn(_:)): return displayURL != nil && nextTextZoom(up: true) != nil
        case #selector(zoomTextOut(_:)): return displayURL != nil && nextTextZoom(up: false) != nil
        case #selector(printPage(_:)), #selector(reloadPage(_:)), #selector(reloadFromOrigin(_:)), #selector(savePageAs(_:)),
             #selector(exportPDF(_:)), #selector(copyPageURL(_:)), #selector(showPageSource(_:)), #selector(useSelectionForFind(_:)),
             #selector(showFind(_:)), #selector(findNextMatch(_:)), #selector(findPreviousMatch(_:)), #selector(duplicateTab(_:)):
            return displayURL != nil
        case #selector(goHome(_:)): return displayURL != nil || session.homeURL != nil
        case #selector(addStartupTab(_:)): return window.attachedSheet == nil && addStartupTabSheet == nil
        case #selector(autofillLogin(_:)): return window.attachedSheet == nil && loginHost != nil
        case #selector(showExtensions(_:)): return window.attachedSheet == nil
        case #selector(closeOtherTabs(_:)): return tabs.count > 1
        case #selector(reopenClosedTab(_:)): return !session.closedTabURLs.isEmpty
        case #selector(selectTabByNumber(_:)): return Self.tab(number: item.tag, in: tabs) != nil
        case #selector(showWebInspector(_:)):
            item.title = WebViewSPI.isInspectorVisible(webView) ? L10n.text("关闭网页检查器") : L10n.text("显示网页检查器")
            return WebViewSPI.hasInspector(webView)
        case #selector(showJavaScriptConsole(_:)): return WebViewSPI.hasInspector(webView)
        case #selector(toggleInspectable(_:)), #selector(restoreLastSession(_:)), #selector(clearHistory(_:)),
             #selector(toggleConfirmBeforeClose(_:)):
            return session.validateMenuItem(item)
        case #selector(showHistory(_:)):
            item.title = showingHistory ? L10n.text("隐藏历史记录") : L10n.text("显示所有历史记录")
            return true
        default: return true
        }
    }

    /// ⌘← / ⌘→ 在地址栏、查找栏里是移到行首 / 行尾：这时让菜单不接，按键交给文本框。
    private func arrowKeyWhileEditing(_ item: NSMenuItem) -> Bool {
        [BrowserMenu.leftArrow, BrowserMenu.rightArrow].contains(item.keyEquivalent) && window.firstResponder is NSTextView
    }

    func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
        if item.action == #selector(showToolbarExtension(_:)) { return window.attachedSheet == nil }
        switch item.itemIdentifier {
        case Item.back: return webView.canGoBack
        case Item.forward: return webView.canGoForward
        case Item.extensions, Item.logins: return window.attachedSheet == nil
        default: return true
        }
    }

    // MARK: - NSToolbarDelegate

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Item.profile, Item.back, Item.forward, .flexibleSpace, Item.privacyReport, Item.address, Item.logins]
            + extensions.records.map(\.toolbarID) + [Item.extensions, .flexibleSpace, Item.share, Item.newTab, Item.tabOverview]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar) + [Item.downloads]
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        switch identifier {
        case Item.profile:
            let item = NSToolbarItem(itemIdentifier: identifier)
            item.view = ProfileBadge(profile: session.profile, accent: session.accent, isPrivate: session.isPrivate)
            item.label = L10n.text("环境")
            item.toolTip = session.startPageDetails.joined(separator: "\n")
            return item
        case Item.back:
            return button(identifier, symbol: "chevron.left", label: L10n.text("后退"), action: #selector(goBack(_:)))
        case Item.forward:
            return button(identifier, symbol: "chevron.right", label: L10n.text("前进"), action: #selector(goForward(_:)))
        case Item.privacyReport:
            return button(identifier, symbol: "shield.lefthalf.filled", label: L10n.text("隐私报告"), action: #selector(showPrivacyReport(_:)))
        case Item.address:
            let item = NSToolbarItem(itemIdentifier: identifier)
            item.view = addressBar
            // 地址栏自己绘制背景，避免系统玻璃与自绘底色叠成双层框。
            item.isBordered = false
            item.label = L10n.text("地址")
            item.visibilityPriority = .high
            return item
        case Item.logins:
            return button(identifier, symbol: "key", label: L10n.text("账号与密码"), action: #selector(showWebsiteLogins(_:)))
        case Item.extensions:
            let item = button(identifier, symbol: "puzzlepiece.extension", label: L10n.text("扩展"), action: #selector(showExtensions(_:)))
            item.visibilityPriority = .high
            return item
        case Item.share:
            let item = NSSharingServicePickerToolbarItem(itemIdentifier: identifier)
            item.delegate = self
            item.label = L10n.text("共享")
            item.toolTip = L10n.text("共享")
            return item
        case Item.downloads:
            return button(identifier, symbol: "arrow.down.circle", label: L10n.text("下载"), action: #selector(showDownloads(_:)))
        case Item.newTab:
            return button(identifier, symbol: "plus", label: L10n.text("新建标签页"), action: #selector(newTab(_:)))
        case Item.tabOverview:
            return button(identifier, symbol: "square.on.square", label: L10n.text("显示所有标签页"), action: #selector(showTabOverview(_:)))
        default:
            guard let record = extensions.records.first(where: { $0.toolbarID == identifier }) else { return nil }
            let item = button(identifier, symbol: "puzzlepiece.extension.fill", label: record.name, action: #selector(showToolbarExtension(_:)))
            if let icon = extensions.toolbarIcon(for: record, in: session.workspace) { item.image = icon }
            item.visibilityPriority = .low
            return item
        }
    }

    private func button(_ identifier: NSToolbarItem.Identifier, symbol: String, label: String, action: Selector) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        item.label = label
        item.toolTip = label
        item.target = self
        item.action = action
        item.isBordered = true
        return item
    }

    func items(for pickerToolbarItem: NSSharingServicePickerToolbarItem) -> [Any] {
        displayURL.map { [$0] } ?? []
    }

    // MARK: - NSWindowDelegate

    func windowDidChangeScreen(_ notification: Notification) { screenParametersChanged(notification) }
    func windowDidChangeBackingProperties(_ notification: Notification) { screenParametersChanged(notification) }

    // 跨屏和拔屏会连发通知。等 AppKit 更新窗口归属后合并处理一次，不重新布局用户窗口。
    @objc private func screenParametersChanged(_ notification: Notification) {
        guard deviceSimulation != nil, !pixelRatioUpdatePending else { return }
        pixelRatioUpdatePending = true
        DispatchQueue.main.async { [weak self] in
            guard let self, let simulation = self.deviceSimulation else { return }
            let previous = self.report[.deviceModel]
            self.updatePixelRatio(simulation)
            self.pixelRatioUpdatePending = false
            if previous != self.report[.deviceModel] { self.session.logCapabilities(for: self.report) }
        }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        if #available(macOS 15.4, *) { session.extensionControllerBecameKey(self) }
        if isShowingProfileInfo {
            do { try session.refreshAccounts() }
            catch { presentStartupTabToast(message: DisplayText.describe(error), undoToken: nil, duration: 3) }
        }
        focusAddressIfWanted()
        autofillWhenReady()
    }

    /// 只有空白的新标签 / 新窗口才把焦点放进地址栏；网页打开的视图、已经开始载入的标签不抢焦点。
    private var shouldFocusAddress: Bool {
        wantsAddressFocus && !isPopup && webView.url == nil && !webView.isLoading
    }

    private func focusAddressIfWanted() {
        guard shouldFocusAddress else { wantsAddressFocus = false; return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard self.shouldFocusAddress else { self.wantsAddressFocus = false; return }
            self.wantsAddressFocus = false
            self.addressBar.focus()
        }
    }

    /// 用户关窗口 / 标签（红叉、⌘W、标签栏上的 ×）。代码直接调 close() 不经过这里。
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        shouldClose(fromCloseButton: Self.isCloseButtonClick(NSApp.currentEvent, in: window))
    }

    /// 返回 AppKit 要不要接着关这个标签：
    /// - ⌘W、标签栏上的 ×：多标签窗口里只关这一个标签，不问（和 Safari 一样）；
    /// - 红叉，或者窗口里只剩这一个标签：等于关窗口，按 `shouldConfirmBeforeClose` 需要时先确认；
    ///   多标签窗口由 `requestCloseWindow` 自己关掉所有标签，这里返回 false。
    func shouldClose(fromCloseButton: Bool) -> Bool {
        guard fromCloseButton || tabs.count == 1 else { return true }
        guard window.attachedSheet == nil else { return false }
        guard tabs.count == 1 else {
            requestCloseWindow()
            return false
        }
        let endsEnvironment = closingWindowEndsEnvironment
        guard BrowserSession.shouldConfirmBeforeClose(enabled: session.confirmsBeforeClose, tabCount: 1,
                                                      browsingPage: displayURL != nil, closesEnvironment: endsEnvironment) else {
            if endsEnvironment { session.saveLastSession(session.openTabURLs) }
            return true
        }
        presentCloseConfirmation(tabCount: 1, closesEnvironment: endsEnvironment) { [weak self] confirmed in
            if confirmed { self?.closeAllTabs(savingSession: endsEnvironment) }
        }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        deviceSimulation = nil
        NotificationCenter.default.removeObserver(self, name: NSApplication.didChangeScreenParametersNotification, object: nil)
        loginTask?.cancel()
        loginPopover?.close()
        extensionsPopover?.close()
        extensionPopup?.close()
        addStartupTabSheet?.dismiss(result: nil)
        addStartupTabSheet = nil
        dismissStartupTabToast()
        session.recordClosedTab(displayURL)
        observations.removeAll()
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        if #available(macOS 15.4, *) { session.extensionControllerWillClose(self) }
        session.controllerClosed(self)
    }

    // MARK: - WKUIDelegate

    /// 网页的 target=_blank / window.open：必须用 WebKit 给的 configuration 新建 WebView 并返回，
    /// window.opener 才在（第三方登录弹窗靠它）。带尺寸的 window.open 开成窗口，其它开成标签，和 Safari 一样。
    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        let forcedWindow = self.webView.openNextAsWindow
        let forcedBackground = self.webView.openNextInBackgroundTab
        self.webView.openNextAsWindow = false
        self.webView.openNextInBackgroundTab = false
        if forcedWindow || windowFeatures.width != nil || windowFeatures.height != nil {
            let size = NSSize(
                width: CGFloat(windowFeatures.width?.doubleValue ?? Double(window.contentLayoutRect.width)),
                height: CGFloat(windowFeatures.height?.doubleValue ?? Double(window.contentLayoutRect.height))
            )
            return session.openWindow(url: nil, configuration: configuration, contentSize: size).webView
        }
        // ⌘点按 / 中键点按 target=_blank 链接也走这里：开在后台（加 ⇧ 切过去），和普通链接一致。
        let flags = navigationAction.modifierFlags
        let background = forcedBackground || ((flags.contains(.command) || navigationAction.buttonNumber == 2) && !flags.contains(.shift))
        return session.openTab(in: self, url: nil, configuration: configuration, background: background).webView
    }

    func webViewDidClose(_ webView: WKWebView) {
        window.close()
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        let alert = pageAlert(frame, message)
        alert.addButton(withTitle: L10n.text("好"))
        alert.beginSheetModal(for: window) { _ in completionHandler() }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        let alert = pageAlert(frame, message)
        alert.addButton(withTitle: L10n.text("好"))
        alert.addButton(withTitle: L10n.text("取消"))
        alert.beginSheetModal(for: window) { completionHandler($0 == .alertFirstButtonReturn) }
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
        let alert = pageAlert(frame, prompt)
        let input = NSTextField(string: defaultText ?? "")
        input.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
        alert.accessoryView = input
        alert.addButton(withTitle: L10n.text("好"))
        alert.addButton(withTitle: L10n.text("取消"))
        alert.window.initialFirstResponder = input
        alert.beginSheetModal(for: window) { completionHandler($0 == .alertFirstButtonReturn ? input.stringValue : nil) }
    }

    private func pageAlert(_ frame: WKFrameInfo, _ message: String) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = L10n.text("%@ 显示：", frame.securityOrigin.host.isEmpty ? L10n.text("此网页") : frame.securityOrigin.host)
        alert.informativeText = message
        return alert
    }

    /// <input type=file>
    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.canChooseFiles = true
        panel.beginSheetModal(for: window) { completionHandler($0 == .OK ? panel.urls : nil) }
    }

    /// 摄像头 / 麦克风：和 Safari 一样每次询问。
    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType, decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        let what: String
        switch type {
        case .camera: what = L10n.text("摄像头")
        case .microphone: what = L10n.text("麦克风")
        case .cameraAndMicrophone: what = L10n.text("摄像头和麦克风")
        @unknown default: what = L10n.text("媒体设备")
        }
        let alert = NSAlert()
        alert.messageText = L10n.text("允许「%@」使用你的%@吗？", origin.host, what)
        alert.addButton(withTitle: L10n.text("允许"))
        alert.addButton(withTitle: L10n.text("不允许"))
        alert.beginSheetModal(for: window) { decisionHandler($0 == .alertFirstButtonReturn ? .grant : .deny) }
    }

    /// WKWebView 默认不告诉网页窗口有多大，网页读到 outerWidth = outerHeight = 0（真 Safari 不会这样，
    /// 指纹脚本常拿它识别嵌入式 WebView）。实现这个委托回调，WebKit 才把真实窗口尺寸交给网页。
    /// 开了高级隐私保护时 WebKit 会让 outer 等于视口，和真 Safari 无痕窗口实测一致。
    @objc(_webView:getWindowFrameWithCompletionHandler:)
    func webViewGetWindowFrame(_ webView: WKWebView, completionHandler: @escaping (CGRect) -> Void) {
        let frame = window.frame
        guard session.device != nil, !window.styleMask.contains(.fullScreen), let screen = window.screen,
              let areas = DeviceSimulation.displayWorkAreas(for: screen) else { return completionHandler(frame) }
        completionHandler(Self.windowFrame(frame, from: areas.host, to: areas.target))
    }

    /// 只换算外框在工作区剩余空间中的相对位置，不移动或缩放真实窗口。
    /// AppKit 的原点在左下角；WebKit 会按目标屏幕高度自行转成左上角坐标。
    static func windowFrame(_ frame: CGRect, from host: CGRect, to target: CGRect) -> CGRect {
        // 用户移出工作区或调整到大于目标屏幕时，不能当作普通初始布局去约束。
        guard host.contains(frame), frame.width <= target.width, frame.height <= target.height else { return frame }
        let dx = host.width - frame.width, dy = host.height - frame.height
        let left = dx > 0 ? (frame.minX - host.minX) / dx : 0.5
        let top = dy > 0 ? (host.maxY - frame.maxY) / dy : 0
        // 外框带半点时，取整后的位移不能超过目标工作区的剩余空间。
        let roomX = target.width - frame.width, roomY = target.height - frame.height
        let x = target.minX + min(roomX, (left * roomX).rounded())
        let y = target.maxY - frame.height - min(roomY, (top * roomY).rounded())
        return CGRect(origin: CGPoint(x: x, y: y), size: frame.size)
    }

    // MARK: - WKNavigationDelegate

    /// 和 Safari 的导航代理一样用 4 参数版本：放行前在这次导航的 WKWebpagePreferences 上确保高级隐私保护位。
    /// 实现了它 WebKit 就只调它（3 参数版本不再被调用，留着给直接调用的地方）。
    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        preferences: WKWebpagePreferences,
        decisionHandler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void
    ) {
        decideNavigation(navigationAction, in: webView) { policy in
            if policy == .allow { self.session.alignNavigationPreferences(preferences) }
            decisionHandler(policy, preferences)
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decideNavigation(navigationAction, in: webView, decisionHandler: decisionHandler)
    }

    private func decideNavigation(_ navigationAction: WKNavigationAction, in webView: WKWebView, decisionHandler: (WKNavigationActionPolicy) -> Void) {
        if navigationAction.shouldPerformDownload {
            decisionHandler(.download)
            return
        }
        // ⌘点按 / 中键点按链接：后台新标签（加 ⇧ 切过去）；⌥点按：下载。和 Safari 一样。
        // 只管在本页里点的链接：新窗口 / 新标签的第一次载入也带着打开它的那次点击（右键菜单、⌘点按）的信息，不能再分流一次。
        let flags = navigationAction.modifierFlags
        if navigationAction.navigationType == .linkActivated, navigationAction.sourceFrame.webView === webView {
            switch Self.linkClickDecision(targetIsMainFrame: navigationAction.targetFrame.map(\.isMainFrame), flags: flags, buttonNumber: navigationAction.buttonNumber) {
            case .openTab(let background):
                if let url = navigationAction.request.url {
                    decisionHandler(.cancel)
                    session.openTab(in: self, url: url, background: background)
                    return
                }
            case .download:
                decisionHandler(.download)
                return
            case .allow:
                break
            }
        }
        if navigationAction.targetFrame?.isMainFrame == true, let url = navigationAction.request.url {
            pendingNavigationURL = url
        }
        decisionHandler(.allow)
    }

    enum LinkClickDecision: Equatable {
        case allow
        case openTab(background: Bool)
        case download
    }

    /// 本页里点链接的分流。`targetIsMainFrame` 为 nil 表示 target=_blank / 新窗口：不在这里截，
    /// 交给 createWebViewWith 用 WebKit 给的 configuration 开新标签，window.opener 和 Referer 才保留（那里同样按 ⌘ / 中键开后台标签）。
    /// 主框架里 ⌘点按 / 中键点按开新标签（不加 ⇧ 在后台）；主框架或新窗口的 ⌥点按下载；子框架里的链接照常。
    static func linkClickDecision(targetIsMainFrame: Bool?, flags: NSEvent.ModifierFlags, buttonNumber: Int) -> LinkClickDecision {
        if targetIsMainFrame == true, flags.contains(.command) || buttonNumber == 2 {
            return .openTab(background: !flags.contains(.shift))
        }
        if targetIsMainFrame != false, flags.contains(.option) { return .download }
        return .allow
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if navigationResponse.isForMainFrame {
            navigationDiagnostics.lastMainFrameStatusCode = (navigationResponse.response as? HTTPURLResponse)?.statusCode
        }
        let disposition = (navigationResponse.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")?.lowercased() ?? ""
        if !navigationResponse.canShowMIMEType || (navigationResponse.isForMainFrame && disposition.hasPrefix("attachment")) {
            decisionHandler(.download)
        } else {
            decisionHandler(.allow)
        }
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        session.downloads.track(download)
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        session.downloads.track(download)
    }

    /// HTTP 基本 / 摘要认证：弹出用户名密码，只在本次会话里记住。
    func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let method = challenge.protectionSpace.authenticationMethod
        guard [NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest, NSURLAuthenticationMethodNTLM].contains(method) else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        guard challenge.previousFailureCount < 3 else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        let alert = NSAlert()
        alert.messageText = L10n.text("登录「%@」", challenge.protectionSpace.host)
        alert.informativeText = challenge.protectionSpace.realm.map { L10n.text("网站要求输入用户名和密码（%@）。", $0) } ?? L10n.text("网站要求输入用户名和密码。")
        let user = NSTextField(string: challenge.proposedCredential?.user ?? "")
        user.placeholderString = L10n.text("用户名")
        let password = NSSecureTextField(string: "")
        password.placeholderString = L10n.text("密码")
        let stack = NSStackView(views: [user, password])
        stack.orientation = .vertical
        stack.frame = NSRect(x: 0, y: 0, width: 260, height: 54)
        alert.accessoryView = stack
        alert.addButton(withTitle: L10n.text("登录"))
        alert.addButton(withTitle: L10n.text("取消"))
        alert.window.initialFirstResponder = user
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else {
                completionHandler(.cancelAuthenticationChallenge, nil)
                return
            }
            completionHandler(.useCredential, URLCredential(user: user.stringValue, password: password.stringValue, persistence: .forSession))
        }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        pendingAutoLogin = false
        loginTask?.cancel()
        loginPopover?.close()
        navigationDiagnostics.lastMainFrameStatusCode = nil
        navigationDiagnostics.redirectCount = 0
    }

    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        navigationDiagnostics.redirectCount += 1
        // 重定向后 webView.url 是新的目标；如果还是旧页面的网址（新地址表示不出来），保留导航决策时记下的那个。
        if let url = webView.url, url != committedURL { pendingNavigationURL = url }
    }

    /// 真正打开了别的网页（点链接、手势后退等）：出错页记下的网址作废，⌘R 重新载入的是当前页。
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        if let failedURL, webView.url != failedURL { self.failedURL = nil }
        committedURL = webView.url
        pendingNavigationURL = nil
        isLoadingErrorPage = false
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        pendingNavigationURL = nil
        updateLoginIndicator()
        pendingAutoLogin = true
        autofillWhenReady()
        // 出错页不记（failedURL 指着它）；起始页、about: 等由历史记录自己过滤掉。
        if failedURL == nil, let url = webView.url { session.history.recordVisit(url, title: webView.title) }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        showErrorPage(error, provisional: true)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        showErrorPage(error, provisional: false)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        FileHandle.standardError.write(Data("[webcontent] 网页进程退出，重新载入\n".utf8))
        webView.reload()
    }

    /// 和 Safari 一样在页面里显示出错原因（不弹窗）。代理连不上时也走这里，不会改走直连。
    private func showErrorPage(_ error: Error, provisional: Bool) {
        let nsError = error as NSError
        let pending = pendingNavigationURL
        if provisional { pendingNavigationURL = nil }
        if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled { return }
        // 102 = 下载等策略变化打断了这次载入。
        if nsError.domain == "WebKitErrorDomain", nsError.code == 102 { return }
        navigationDiagnostics.lastErrorDomain = nsError.domain
        navigationDiagnostics.lastErrorCode = nsError.code
        FileHandle.standardError.write(Data("[load-error] \(nsError.domain) \(nsError.code) \(nsError.localizedDescription)\n".utf8))
        if isLoadingErrorPage {
            // 出错页自己没载入成功：不再生成新的出错页。
            isLoadingErrorPage = false
            FileHandle.standardError.write(Data("[load-error] 出错页本身载入失败，保留当前页面\n".utf8))
            return
        }
        guard let url = Self.errorPageURL(for: nsError, provisional: provisional, pending: pending, current: webView.url) else {
            // 不知道是哪个网址出错（错误里没有失败网址、也不是我们记下的导航）：不能拿正在显示的正常页面顶替。
            FileHandle.standardError.write(Data("[load-error] 错误里没有失败网址，保留当前页面\n".utf8))
            return
        }
        failedURL = url
        isLoadingErrorPage = true
        let pageTitle = Self.escape(L10n.text("无法打开页面"))
        let heading = Self.escape(L10n.text("无法打开该页面"))
        let message = Self.escape(L10n.text("无法打开“%@”，因为：%@", url.host ?? url.absoluteString, Self.errorReason(nsError)))
        let html = """
        <!doctype html><html><head><meta charset="utf-8"><title>\(pageTitle)</title><style>
        :root { color-scheme: light dark; }
        body { font: -apple-system-body; font-family: -apple-system; margin: 0; height: 100vh; display: flex; align-items: center; justify-content: center; background: Canvas; }
        main { max-width: 520px; text-align: center; color: GrayText; padding: 24px; }
        h1 { font-size: 22px; font-weight: 600; color: CanvasText; margin: 0 0 12px; }
        p { font-size: 14px; line-height: 1.5; margin: 0; }
        </style></head><body><main><h1>\(heading)</h1>
        <p>\(message)</p></main></body></html>
        """
        webView.loadSimulatedRequest(URLRequest(url: url), responseHTML: html)
    }

    /// 出错页挂在哪个网址上：错误里带的失败网址 → 失败网址字符串 →（没提交的导航）这次导航要去的网址 →（已提交的导航）当前网址。
    /// 没提交的导航失败时 webView.url 还是之前正常显示的页面，不能拿它当失败网址，否则正常页面会被一张写着它自己网址的出错页盖掉
    /// （例如 CFNetwork 因为网址表示不出来报 -1000 bad URL 时，错误里没有失败网址）。都没有就返回 nil，保留当前页面。
    static func errorPageURL(for error: NSError, provisional: Bool, pending: URL?, current: URL?) -> URL? {
        if let url = error.userInfo[NSURLErrorFailingURLErrorKey] as? URL { return url }
        if let text = error.userInfo[NSURLErrorFailingURLStringErrorKey] as? String, let url = URL(string: text), url.scheme != nil {
            return url
        }
        return provisional ? pending : current
    }

    /// 常见网络错误用中文说明，后面附上系统原文（便于对照日志）。
    static func errorReason(_ error: NSError) -> String {
        let reason: String?
        switch (error.domain, error.code) {
        case (NSURLErrorDomain, NSURLErrorBadURL), (NSURLErrorDomain, NSURLErrorUnsupportedURL), ("WebKitErrorDomain", 101):
            reason = L10n.text("网址无效")
        case (NSURLErrorDomain, NSURLErrorCannotFindHost), (NSURLErrorDomain, NSURLErrorDNSLookupFailed):
            reason = L10n.text("找不到服务器")
        case (NSURLErrorDomain, NSURLErrorCannotConnectToHost):
            reason = L10n.text("无法连接服务器")
        case (NSURLErrorDomain, NSURLErrorTimedOut):
            reason = L10n.text("连接超时")
        case (NSURLErrorDomain, NSURLErrorNotConnectedToInternet):
            reason = L10n.text("没有连接到互联网")
        case (NSURLErrorDomain, NSURLErrorNetworkConnectionLost):
            reason = L10n.text("网络连接中断")
        case (NSURLErrorDomain, NSURLErrorSecureConnectionFailed),
             (NSURLErrorDomain, NSURLErrorServerCertificateHasBadDate),
             (NSURLErrorDomain, NSURLErrorServerCertificateUntrusted),
             (NSURLErrorDomain, NSURLErrorServerCertificateHasUnknownRoot),
             (NSURLErrorDomain, NSURLErrorServerCertificateNotYetValid):
            reason = L10n.text("无法建立安全连接")
        default:
            reason = nil
        }
        guard let reason else { return error.localizedDescription }
        return L10n.text("%@（%@）", reason, error.localizedDescription)
    }

    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }

    // MARK: - 脱敏诊断

    /// 当前窗口的环境诊断摘要（JSON）。只含环境模式、内核 / UA 版本、各项能力状态、机型目标视口与实际视口、
    /// 是否网页弹窗和脱敏的导航状态；不含环境名、环境 id、出站描述、网址的 query / fragment、Cookie、账号或令牌。
    func sanitizedDiagnosticsSummary() -> String {
        let capabilities = Dictionary(uniqueKeysWithValues: PrivacyFeature.allCases.map { feature -> (String, Any) in
            let state = report[feature]
            // 代理的说明里有服务器地址，只给状态。
            let detail = feature == .proxy ? nil : state.detail.map(Self.redact)
            return (feature.rawValue, ["state": state.name, "detail": detail as Any? ?? NSNull()])
        })
        let device: Any = session.device.map { model -> [String: Any] in
            [
                "model": model.id,
                "dpr": [
                    "target": model.scale,
                    "state": pixelRatio?.state.name as Any? ?? NSNull(),
                    "status": pixelRatio?.evidence["dpr"]?.status as Any? ?? NSNull(),
                    "observed": pixelRatio?.evidence["dpr"]?.observed as Any? ?? NSNull(),
                ] as [String: Any],
                "recommendedViewport": Self.sizeJSON(model.viewportSize),
                "targetViewport": viewportFit.map { Self.sizeJSON($0.target) } as Any? ?? NSNull(),
                "newWindowViewport": viewportFit.map { Self.sizeJSON($0.actual) } as Any? ?? NSNull(),
                "scaledToFitScreen": viewportFit?.isScaled ?? false,
            ]
        } ?? NSNull()
        let summary: [String: Any] = [
            "environment": [
                "mode": session.profile.mode.rawValue,
                "private": session.isPrivate,
                "inspectable": session.inspectable,
                "openTabs": session.openControllers.count,
            ],
            "engine": [
                "webKit": SafarierWebKitInfo.systemWebKitVersion as Any? ?? NSNull(),
                "safari": SafarierWebKitInfo.installedSafariVersion as Any? ?? NSNull(),
                "userAgentApplicationName": webView.configuration.applicationNameForUserAgent as Any? ?? NSNull(),
                "customUserAgent": webView.customUserAgent.flatMap { $0.isEmpty ? nil : $0 } as Any? ?? NSNull(),
            ],
            "capabilities": capabilities,
            "device": device,
            "window": [
                "isPopup": isPopup,
                "tabsInWindow": tabs.count,
                "frameSize": Self.sizeJSON(window.frame.size),
                "webViewViewport": Self.sizeJSON(webView.bounds.size),
            ],
            "navigation": [
                "page": Self.sanitizeURL(displayURL) as Any? ?? NSNull(),
                "isLoading": webView.isLoading,
                "showingErrorPage": failedURL != nil,
                "lastMainFrameStatusCode": navigationDiagnostics.lastMainFrameStatusCode as Any? ?? NSNull(),
                "redirectCount": navigationDiagnostics.redirectCount,
                "lastError": navigationDiagnostics.lastErrorDomain.map { domain -> [String: Any] in
                    ["domain": domain, "code": navigationDiagnostics.lastErrorCode ?? 0]
                } as Any? ?? NSNull(),
            ],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else {
            return "{}"
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// 只留 `scheme://host/path`：去掉用户名密码、端口、query 和 fragment，host 转小写。
    /// 没有 host 的网址（about:、data:、blob:、file: 等）只留 scheme；about: 保留页面名（about:blank）。
    static func sanitizeURL(_ url: URL?) -> String? {
        guard let url, let scheme = url.scheme?.lowercased(), !scheme.isEmpty else { return nil }
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        guard let host = components?.percentEncodedHost, !host.isEmpty else {
            guard scheme == "about" else { return "\(scheme):" }
            // 新版 Foundation 把 about:blank#x 的 # 编码进路径（blank%23x），所以只取开头的页面名。
            let page = (components?.percentEncodedPath ?? "").prefix { $0.isLetter || $0.isNumber || $0 == "-" }
            return "about:\(page)"
        }
        var clean = URLComponents()
        clean.scheme = scheme
        clean.percentEncodedHost = host.lowercased()
        let path = components?.percentEncodedPath ?? ""
        clean.percentEncodedPath = path.isEmpty ? "/" : path
        return clean.string
    }

    /// 能力说明里可能带出的标识：网址只留 scheme://host/path，UUID 和 IPv4 地址换成占位符。
    private static let urlPattern = try! NSRegularExpression(pattern: #"[A-Za-z][A-Za-z0-9+.-]*://[^\s，。；、）)\]]+"#)

    static func redact(_ text: String) -> String {
        var result = text
        for match in urlPattern.matches(in: result, range: NSRange(result.startIndex..., in: result)).reversed() {
            guard let range = Range(match.range, in: result) else { continue }
            let replacement = URL(string: String(result[range])).flatMap(sanitizeURL) ?? "<url>"
            result.replaceSubrange(range, with: replacement)
        }
        result = result.replacingOccurrences(of: #"[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}"#, with: "<uuid>", options: .regularExpression)
        result = result.replacingOccurrences(of: #"\b(?:\d{1,3}\.){3}\d{1,3}\b"#, with: "<ip>", options: .regularExpression)
        return result
    }

    private static func sizeJSON(_ size: CGSize) -> [Int] {
        [Int(size.width.rounded()), Int(size.height.rounded())]
    }
}

/// 工具栏与内置标签共用应用图标，保留环境色、环境名与私密浏览标记。
@MainActor
final class ProfileBadge: NSView {
    /// 圆形色块，左右留出边距：新版工具栏把左侧几项包在一个两端是半圆的胶囊里，方块或贴边会顶出圆弧。
    static let dotDiameter: CGFloat = 22
    static let leadingInset: CGFloat = 8
    static let trailingInset: CGFloat = 6

    let dot = NSView()

    static func icon(size: CGFloat) -> NSImageView {
        let view = NSImageView(image: NSImage(named: "AppIcon") ?? NSApp.applicationIconImage)
        view.imageScaling = .scaleProportionallyUpOrDown
        view.translatesAutoresizingMaskIntoConstraints = false
        view.setAccessibilityLabel(L10n.applicationName)
        NSLayoutConstraint.activate([
            view.widthAnchor.constraint(equalToConstant: size),
            view.heightAnchor.constraint(equalToConstant: size),
        ])
        return view
    }

    init(profile: Profile, accent: NSColor, isPrivate: Bool) {
        super.init(frame: .zero)
        let icon = Self.icon(size: Self.dotDiameter)
        dot.wantsLayer = true
        dot.layer?.backgroundColor = accent.withAlphaComponent(0.18).cgColor
        dot.layer?.cornerRadius = Self.dotDiameter / 2
        dot.addSubview(icon)
        let name = NSTextField(labelWithString: isPrivate ? L10n.text("%@ · 私密浏览", profile.name) : profile.name)
        name.font = .systemFont(ofSize: 12, weight: .medium)
        name.textColor = .secondaryLabelColor
        name.lineBreakMode = .byTruncatingTail
        let stack = NSStackView(views: [dot, name])
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: Self.dotDiameter),
            dot.heightAnchor.constraint(equalToConstant: Self.dotDiameter),
            icon.centerXAnchor.constraint(equalTo: dot.centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: dot.centerYAnchor),
            name.widthAnchor.constraint(lessThanOrEqualToConstant: 160),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.leadingInset),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.trailingInset),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            heightAnchor.constraint(equalToConstant: 24),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}
