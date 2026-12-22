import AppKit
import WebKit
import SafarierCore

/// 单个扩展在当前浏览会话中的状态，区别于工作区里保存的启用设置。
public enum WebExtensionLoadState: Equatable, Sendable {
    case pending
    case loaded
    case failed(String)
}

@MainActor
public protocol WebExtensionRuntimeProtocol: AnyObject {
    /// 本次启动启用且尚未被替换或删除的扩展。新版由下次启动加载。
    var records: [SafarierExtensionRecord] { get }
    var states: [UUID: WebExtensionLoadState] { get }
    func refreshPackages() throws
    func waitUntilSettled() async
    func load(_ record: SafarierExtensionRecord) async
    func unload(_ record: SafarierExtensionRecord)
    func popup(for id: UUID) -> NSPopover?
    func hasPopup(for id: UUID) -> Bool
    @available(macOS 15.4, *) func didOpenWindow(_ window: any WKWebExtensionWindow)
    @available(macOS 15.4, *) func didCloseWindow(_ window: any WKWebExtensionWindow)
    @available(macOS 15.4, *) func didOpenTab(_ tab: any WKWebExtensionTab)
    @available(macOS 15.4, *) func didCloseTab(_ tab: any WKWebExtensionTab, windowIsClosing: Bool)
    @available(macOS 15.4, *) func didFocusWindow(_ window: (any WKWebExtensionWindow)?)
    @available(macOS 15.4, *) func didActivateTab(_ tab: any WKWebExtensionTab, previousActiveTab: (any WKWebExtensionTab)?)
}

public extension WebExtensionRuntimeProtocol {
    @available(macOS 15.4, *) func didOpenWindow(_ window: any WKWebExtensionWindow) {}
    @available(macOS 15.4, *) func didCloseWindow(_ window: any WKWebExtensionWindow) {}
    @available(macOS 15.4, *) func didOpenTab(_ tab: any WKWebExtensionTab) {}
    @available(macOS 15.4, *) func didCloseTab(_ tab: any WKWebExtensionTab, windowIsClosing: Bool) {}
    @available(macOS 15.4, *) func didFocusWindow(_ window: (any WKWebExtensionWindow)?) {}
    @available(macOS 15.4, *) func didActivateTab(_ tab: any WKWebExtensionTab, previousActiveTab: (any WKWebExtensionTab)?) {}
}

@MainActor
@available(macOS 15.4, *)
public final class WebExtensionRuntime: WebExtensionRuntimeProtocol {
    public let controller: WKWebExtensionController
    public private(set) var records: [SafarierExtensionRecord]
    public var states: [UUID: WebExtensionLoadState] { entries.mapValues { $0.state } }

    private let workspace: SafarierWorkspace
    private var entries: [UUID: Entry] = [:]

    @MainActor private struct Entry {
        var task: Task<Void, Never>?
        var context: WKWebExtensionContext?
        var failure: String?

        // 弹窗资源等错误可能在 load 返回之后才出现在上下文里。
        var state: WebExtensionLoadState {
            if let failure { return .failed(failure) }
            guard let context else { return .pending }
            if let error = context.errors.first { return .failed(describe(error)) }
            return context.isLoaded ? .loaded : .failed(L10n.text("扩展上下文未加载。"))
        }
    }

    private static func describe(_ error: Error) -> String {
        let error = error as NSError
        return L10n.text("WebKit 扩展错误：%@（代码 %lld）", error.domain, error.code)
    }

    init(controller: WKWebExtensionController, workspace: SafarierWorkspace, records: [SafarierExtensionRecord]) {
        self.controller = controller
        self.workspace = workspace
        self.records = records
        for record in records { entries[record.id] = Entry() }
    }

    public func start() {
        for record in records where entries[record.id]?.state == .pending {
            _ = loadTask(for: record)
        }
    }

    public func waitUntilSettled() async {
        while let task = entries.values.lazy.compactMap(\.task).first { await task.value }
    }

    public func refreshPackages() throws {
        if !records.isEmpty { _ = try reconcilePackages() }
    }

    /// 开关的变化不改动本次启动列表，但被替换的包连同未完成的加载任务必须一起失效。
    private func reconcilePackages() throws -> Set<UUID> {
        let installed = Set(try workspace.extensionRecords().map(\.packageID))
        for record in records where !installed.contains(record.packageID) { stop(record.id) }
        records.removeAll { !installed.contains($0.packageID) }
        return installed
    }

    public func load(_ record: SafarierExtensionRecord) async {
        do {
            guard try reconcilePackages().contains(record.packageID) else { return }
        } catch {
            stop(record.id, failure: L10n.text("无法读取扩展元数据。"))
            return
        }
        if case .failed = entries[record.id]?.state { unload(record) }
        await loadTask(for: record)?.value
    }

    /// 启动和手动加载共用同一个任务。卸载后，即使旧的 WebKit 解析完成也不能覆盖新状态。
    private func loadTask(for record: SafarierExtensionRecord) -> Task<Void, Never>? {
        let id = record.id
        if let entry = entries[id], entry.task != nil || entry.context != nil { return entry.task }
        let baseURL = workspace.extensionResourceURL(for: record)
        let task = Task { @MainActor [weak self] in
            guard !Task.isCancelled else { return }
            do {
                let webExtension = try await WKWebExtension(resourceBaseURL: baseURL)
                guard let self, !Task.isCancelled else { return }
                if let error = webExtension.errors.first { throw error }
                let context = WKWebExtensionContext(for: webExtension)
                context.uniqueIdentifier = id.uuidString
                context.isInspectable = false
                // 临时环境使用非持久数据存储；启用的扩展须获准访问该私密会话才能注入内容脚本。
                context.hasAccessToPrivateData = !self.controller.configuration.defaultWebsiteDataStore.isPersistent
                // 启用扩展的环境同时启用其清单站点权限，以及浏览器自动执行的 API 权限（存储、Cookie、脚本注入、标签页）。
                for permission in [WKWebExtension.Permission.storage, .cookies, .scripting, .tabs, .nativeMessaging]
                    where webExtension.requestedPermissions.contains(permission) {
                    context.setPermissionStatus(.grantedExplicitly, for: permission)
                }
                for pattern in webExtension.requestedPermissionMatchPatterns {
                    context.setPermissionStatus(.grantedExplicitly, for: pattern)
                }
                try self.controller.load(context)
                let entry = Entry(context: context)
                self.entries[id] = entry
                if case .failed(let reason) = entry.state {
                    self.stop(id, failure: reason)
                } else if context.webViewConfiguration?.websiteDataStore !== self.controller.configuration.defaultWebsiteDataStore {
                    self.stop(id, failure: WebExtensionSupport.isolationFailure)
                }
            } catch {
                guard !Task.isCancelled else { return }
                self?.entries[id] = Entry(failure: Self.describe(error))
            }
        }
        entries[id] = Entry(task: task)
        return task
    }

    public func unload(_ record: SafarierExtensionRecord) {
        stop(record.id)
    }

    private func stop(_ id: UUID, failure: String? = nil) {
        guard let entry = entries[id] else { return }
        entry.task?.cancel()
        do {
            if let context = entry.context, context.isLoaded {
                context.action(for: nil)?.closePopup()
                try controller.unload(context)
            }
            entries[id] = failure.map { Entry(failure: $0) }
        } catch {
            entries[id]?.failure = Self.describe(error)
        }
    }

    private func popupAction(for id: UUID) -> WKWebExtension.Action? {
        guard let entry = entries[id], entry.state == .loaded,
              let action = entry.context?.action(for: nil), action.isEnabled, action.presentsPopup else { return nil }
        return action
    }

    public func hasPopup(for id: UUID) -> Bool {
        popupAction(for: id) != nil
    }

    public func popup(for id: UUID) -> NSPopover? {
        popupAction(for: id)?.popupPopover
    }

    public func didOpenWindow(_ window: any WKWebExtensionWindow) { controller.didOpenWindow(window) }
    public func didCloseWindow(_ window: any WKWebExtensionWindow) { controller.didCloseWindow(window) }
    public func didOpenTab(_ tab: any WKWebExtensionTab) { controller.didOpenTab(tab) }
    public func didCloseTab(_ tab: any WKWebExtensionTab, windowIsClosing: Bool) {
        controller.didCloseTab(tab, windowIsClosing: windowIsClosing)
    }
    public func didFocusWindow(_ window: (any WKWebExtensionWindow)?) { controller.didFocusWindow(window) }
    public func didActivateTab(_ tab: any WKWebExtensionTab, previousActiveTab: (any WKWebExtensionTab)?) {
        controller.didActivateTab(tab, previousActiveTab: previousActiveTab)
    }
}

public enum WebExtensionSupport {
    fileprivate static let isolationFailure = L10n.text("无法确认扩展使用当前环境的数据存储和代理设置，已停止加载。")

    /// 仅为当前环境关联扩展控制器；页面是否注入由扩展清单的匹配规则和已授予的站点权限决定。
    @MainActor
    public static func attach(
        profile: Profile,
        workspace: SafarierWorkspace,
        to configuration: WKWebViewConfiguration
    ) -> (runtime: (any WebExtensionRuntimeProtocol)?, state: CapabilityState) {
        guard #available(macOS 15.4, *) else {
            return (nil, .unavailable(L10n.text("原生扩展需要 macOS 15.4 或更高版本。")))
        }
        let store = configuration.websiteDataStore
        let matchesProfile = profile.mode == .persistent ? store.identifier == profile.id : !store.isPersistent
        let proxies = store.proxyConfigurations
        let matchesProxy = profile.outbound == .direct(bypassSystemProxy: false)
            ? proxies.isEmpty : proxies.count == 1 && !proxies[0].allowFailover
        guard matchesProfile, matchesProxy, let template = configuration.copy() as? WKWebViewConfiguration else {
            return (nil, .degraded(isolationFailure))
        }

        let records: [SafarierExtensionRecord]
        do {
            records = try workspace.enabledExtensions()
        } catch {
            return (nil, .degraded(L10n.text("无法读取扩展元数据。")))
        }

        // 扩展控制器必须和环境网页共享 WebKit 内容控制器，才能执行清单声明的原生内容脚本。
        let settings = profile.mode == .persistent
            ? WKWebExtensionController.Configuration(identifier: profile.id)
            : WKWebExtensionController.Configuration.nonPersistent()
        settings.webViewConfiguration = template
        settings.defaultWebsiteDataStore = store
        let controller = WKWebExtensionController(configuration: settings)
        let actual = controller.configuration
        guard actual.isPersistent == store.isPersistent, actual.identifier == store.identifier,
              actual.defaultWebsiteDataStore === store, actual.webViewConfiguration.websiteDataStore === store else {
            return (nil, .degraded(isolationFailure))
        }
        configuration.webExtensionController = controller
        guard configuration.webExtensionController === controller else {
            return (nil, .degraded(isolationFailure))
        }
        let runtime = WebExtensionRuntime(controller: controller, workspace: workspace, records: records)
        runtime.start()
        let state: CapabilityState = records.isEmpty
            ? .notRequested
            : .unverified(L10n.text("已安排加载 %lld 个原生扩展，结果以运行时状态为准。", records.count))
        return (runtime, state)
    }

    public static var isRuntimeAvailable: Bool {
        if #available(macOS 15.4, *) { return true }
        return false
    }
}
