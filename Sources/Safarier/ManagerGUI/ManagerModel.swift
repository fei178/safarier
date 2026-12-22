import AppKit
import SwiftUI
import SafarierCore
import SafarierNetwork
import SafarierObjCSupport
import SafarierWebKit

enum ProfileQuickField: Hashable, Identifiable {
    case name, notes

    var id: Self { self }

    var keyPath: WritableKeyPath<Profile, String> {
        switch self {
        case .name: return \.name
        case .notes: return \.notes
        }
    }
}

enum ProfileQuickEditError: LocalizedError {
    case fieldChanged

    var errorDescription: String? {
        L10n.text("此字段已在其他位置修改，请重新打开快捷编辑。")
    }
}

enum RunState: CaseIterable {
    case stopped
    /// 已经起了 Runner 进程，还没拿到 profile 锁。
    case starting
    case running
}

/// profile 的出站：直连、独立代理，或订阅节点（启动时经 sing-box 转成本地 SOCKS5）。
enum ProxyBinding {
    case direct
    case localDirect
    case custom
    case proxy(ProxySettings)
    /// proxyID 指向的代理已经被删除。
    case missing(UUID)
    case node(Subscription, SubscriptionNode)
    /// 绑定的订阅被删了，或刷新后没有这个名字的节点了。
    case missingNode(subscription: String?, node: String)
}

/// 图形管理器的状态。数据都在 SafarierWorkspace 的 JSON 里，这里只是读进来的副本；
/// 命令行在别处改了数据，窗口回到前台时会重新读。
@MainActor
final class ManagerModel: ObservableObject {
    enum ProxyTestState: Equatable {
        case queued
        case running
        case success(ProxyConnectionResult)
        case failure(String)
    }

    struct NodeTestKey: Hashable {
        let subscriptionID: UUID
        let nodeID: UUID
    }

    enum Selection: Hashable {
        case newProfile
        case bulkProfiles
        case proxies
        case subscriptions
        case extensions
        case profile(UUID)
        case subscription(UUID)
        case proxy(UUID)
    }

    enum Sheet: Identifiable {
        case newSubscription
        case renameSubscription(Subscription)
        case newProxy
        case editProxy(ProxySettings)
        case importCookies(Profile)
        case installExtension(ExtensionPackage)

        var id: String {
            switch self {
            case .newSubscription: return "new-subscription"
            case .renameSubscription(let subscription): return "rename-subscription-\(subscription.id.uuidString)"
            case .newProxy: return "new-proxy"
            case .editProxy(let proxy): return "edit-proxy-\(proxy.id.uuidString)"
            case .importCookies(let profile): return "import-cookies-\(profile.id.uuidString)"
            case .installExtension: return "install-extension"
            }
        }
    }

    enum Confirmation {
        case deleteProfile(Profile)
        case deleteProfiles([Profile])
        case purgeProfile(Profile)
        case deleteSubscription(Subscription)
        case deleteProxy(ProxySettings)
        case deleteExtension(SafarierExtensionRecord)
    }

    struct Message: Identifiable {
        let id = UUID()
        var title: String
        var detail: String
    }

    let workspace: SafarierWorkspace
    let credentialStore: any CredentialStore
    private let proxyTester: ProxyConnectionTester.Test
    private var proxyTestTasks: [UUID: Task<Void, Never>] = [:]
    @Published private(set) var proxyTests: [UUID: ProxyTestState] = [:]
    private let nodeBatchTester: ProxyConnectionTester.NodeBatchTest
    private var nodeTestTasks: [UUID: Task<Void, Never>] = [:]
    private var nodeTestQueue: [UUID: [SubscriptionNode]] = [:]
    private var nodeTestRuns: [UUID: UUID] = [:]
    @Published private(set) var nodeTests: [NodeTestKey: ProxyTestState] = [:]

    @Published private(set) var profiles: [Profile] = []
    @Published private(set) var organization = ProfileOrganization()
    @Published private(set) var lastIPs: [String: String] = [:]
    @Published private(set) var profileNumbers = ProfileNumbers()
    @Published private(set) var proxies: [ProxySettings] = []
    @Published private(set) var proxyCredentialRevision = 0
    @Published private(set) var subscriptions: [Subscription] = []
    @Published private(set) var extensions: [SafarierExtensionRecord] = []
    @Published private(set) var processingExtension = false
    @Published private(set) var running: Set<UUID> = []
    @Published private(set) var starting: Set<UUID> = []
    /// 正在拉取的订阅。
    @Published private(set) var refreshing: Set<UUID> = []
    /// 正在清理网站数据的 profile。
    @Published private(set) var purging: Set<UUID> = []
    @Published private(set) var deletingProfiles: Set<UUID> = []
    @Published var selection: Selection?
    @Published var profileList = ProfileListState()
    @Published var profileEditorFocus: ProfileEditorField?
    @Published var profileListRevealID: UUID?
    @Published var profileListScrollRequest: UUID?
    let bulkProfiles = BulkProfileCreation()
    private(set) lazy var newProfileEditor = ProfileEditorState(original: nil)
    @Published private(set) var requestedStops = Set<UUID>()
    @Published private(set) var runnerFailures: [UUID: Message] = [:]
    @Published var sheet: Sheet?
    @Published var confirmation: Confirmation?
    @Published var message: Message?

    private var profileEditors: [UUID: ProfileEditorState] = [:]

    func editor(for profile: Profile) -> ProfileEditorState {
        if let editor = profileEditors[profile.id] { return editor }
        let editor = ProfileEditorState(original: profile)
        profileEditors[profile.id] = editor
        return editor
    }

    private func requireSavedProfile(_ profile: Profile) -> Bool {
        guard hasPendingEdits(profile.id) else { return true }
        message = Message(title: L10n.text("环境还有未保存的修改"), detail: L10n.text("请先在编辑页保存或还原修改。"))
        return false
    }

    private var orphanCleanupTask: Task<Void, Never>?
    private var accountPasswordMigrationTask: Task<Void, Never>?
    private var monitor: Timer?
    private var activationObserver: NSObjectProtocol?
    private var profilesSyncObserver: NSObjectProtocol?

    init(workspace: SafarierWorkspace, credentials: (any CredentialStore)? = nil,
         proxyTester: @escaping ProxyConnectionTester.Test = { try await ProxyConnectionTester.check(proxy: $0, password: $1) },
         nodeTester: ProxyConnectionTester.NodeTest? = nil,
         nodeBatchTester: ProxyConnectionTester.NodeBatchTest? = nil) {
        self.workspace = workspace
        self.credentialStore = credentials ?? workspace.credentialStore
        self.proxyTester = proxyTester
        if let nodeBatchTester { self.nodeBatchTester = nodeBatchTester }
        else if let nodeTester {
            self.nodeBatchTester = { nodes, update in
                try await ProxyConnectionTester.checkConcurrently(nodes: nodes, using: nodeTester, update: update)
            }
        } else {
            self.nodeBatchTester = { try await ProxyConnectionTester.check(nodes: $0, update: $1) }
        }
        reload()
    }

    deinit {
        orphanCleanupTask?.cancel()
        accountPasswordMigrationTask?.cancel()
        for task in proxyTestTasks.values { task.cancel() }
        for task in nodeTestTasks.values { task.cancel() }
        monitor?.invalidate()
        if let activationObserver {
            NotificationCenter.default.removeObserver(activationObserver)
        }
        if let profilesSyncObserver {
            DistributedNotificationCenter.default().removeObserver(profilesSyncObserver)
        }
    }

    // MARK: - 读取

    func reload() {
        do {
            let (profiles, numbers, catalog, lastIPs) = try workspace.profiles.profileListSnapshot()
            let proxies = try workspace.proxies.all()
            let subscriptions = try workspace.subscriptions.all()
            for (id, editor) in profileEditors {
                if let profile = profiles.first(where: { $0.id == id }) {
                    editor.receive(profile)
                } else {
                    profileEditors.removeValue(forKey: id)
                }
            }
            if profiles != self.profiles {
                self.profiles = profiles
                let ids = Set(profiles.map(\.id))
                profileList.checked.formIntersection(ids)
                runnerFailures = runnerFailures.filter { ids.contains($0.key) }
            }
            scheduleAccountPasswordMigration(in: profiles)
            if catalog != organization {
                organization = catalog
                if case .group(let id) = profileList.groupFilter, !catalog.groups.contains(where: { $0.id == id }) {
                    profileList.groupFilter = .all
                }
            }
            if lastIPs != self.lastIPs { self.lastIPs = lastIPs }
            if numbers != profileNumbers { profileNumbers = numbers }
            if proxies != self.proxies {
                let previous = Dictionary(uniqueKeysWithValues: self.proxies.map { ($0.id, $0) })
                let current = Dictionary(uniqueKeysWithValues: proxies.map { ($0.id, $0) })
                let changed = Set(previous.keys).union(current.keys).filter { previous[$0] != current[$0] }
                // 前置变化也会改变出口代理的测试结果；只取消受影响的出口，不打断其它代理的测试。
                for id in changed { cancelProxyTest(id) }
                for exit in proxies where exit.upstream?.proxyID.map(changed.contains) == true { cancelProxyTest(exit.id) }
                self.proxies = proxies
            }
            if subscriptions != self.subscriptions {
                let previous = Dictionary(uniqueKeysWithValues: self.subscriptions.map { ($0.id, $0) })
                for old in self.subscriptions where subscriptions.first(where: { $0.id == old.id })?.nodes != old.nodes {
                    cancelNodeTests(subscriptionID: old.id)
                    nodeTests = nodeTests.filter { $0.key.subscriptionID != old.id }
                }
                for exit in proxies {
                    guard let id = exit.upstream?.subscriptionID else { continue }
                    if previous[id] != subscriptions.first(where: { $0.id == id }) { cancelProxyTest(exit.id) }
                }
                self.subscriptions = subscriptions
            }
        } catch {
            report(L10n.text("读取数据失败"), error)
        }
        refreshRunningState()
        if selection == .extensions { reloadExtensions() }
        switch selection {
        case .profile(let id) where profile(id) == nil: selection = nil
        case .subscription(let id) where subscription(id) == nil: selection = nil
        case .proxy(let id) where proxy(id) == nil: selection = nil
        default: break
        }
    }

    /// Runner 是独立进程，状态只能看锁：定时轮询，回到前台时顺便重读数据。
    func startMonitoring() {
        guard monitor == nil else { return }
        monitor = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshRunningState() }
        }
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload() }
        }
        startObservingProfilesSync()
        cleanUpExtensionPackages()
    }

    /// 监听同工作目录的跨进程环境配置变更通知（例如浏览器按 ⌘D 新增/撤销启动页签后即时刷新）。
    func startObservingProfilesSync() {
        stopObservingProfilesSync()
        profilesSyncObserver = DistributedNotificationCenter.default().addObserver(
            forName: ProfilesSyncNotification.notificationName,
            object: ProfilesSyncNotification.workspaceScope(for: workspace.root),
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload() }
        }
    }

    func stopObservingProfilesSync() {
        if let profilesSyncObserver {
            DistributedNotificationCenter.default().removeObserver(profilesSyncObserver)
            self.profilesSyncObserver = nil
        }
    }

    func refreshRunningState() {
        // 后台清理也会暂时持有 profile 锁；管理器自己的锁不能当成运行中的 Runner。
        let now = Set(profiles.map(\.id).filter {
            workspace.isRunning($0) && workspace.runnerPID($0) != getpid()
        })
        if now != running { running = now }
        if !requestedStops.isSubset(of: now) { requestedStops.formIntersection(now) }
        if !starting.isDisjoint(with: now) { starting.subtract(now) }
        guard orphanCleanupTask == nil else { return }
        let idle = profiles.map(\.id).filter { !now.contains($0) && !starting.contains($0) }
        guard !idle.isEmpty else { return }
        // SIGTERM 的等待最多两秒；连同拿锁和进程身份核验一起放到后台，同一时间只清理一批。
        orphanCleanupTask = Task.detached(priority: .utility) { [weak self, workspace] in
            for id in idle {
                guard !Task.isCancelled else { break }
                SingboxProcessManager.reapOrphanIfIdle(profileID: id, workspace: workspace)
            }
            await self?.orphanCleanupFinished()
        }
    }

    private func orphanCleanupFinished() {
        orphanCleanupTask = nil
    }

    func profile(_ id: UUID) -> Profile? { profiles.first { $0.id == id } }
    func subscription(_ id: UUID) -> Subscription? { subscriptions.first { $0.id == id } }
    func proxy(_ id: UUID) -> ProxySettings? { proxies.first { $0.id == id } }

    func profiles(using proxy: ProxySettings) -> [Profile] {
        let exits = Set(proxies.filter { $0.upstream?.proxyID == proxy.id }.map(\.id))
        return profiles.filter { $0.proxyID == proxy.id || $0.proxyID.map(exits.contains) == true }
    }

    func proxies(using proxy: ProxySettings) -> [ProxySettings] {
        proxies.filter { $0.upstream?.proxyID == proxy.id }
    }

    func proxies(using subscription: Subscription) -> [ProxySettings] {
        proxies.filter { $0.upstream?.subscriptionID == subscription.id }
    }

    func upstreamName(_ upstream: ProxyUpstream) -> String {
        switch upstream {
        case .proxy(let id): return proxy(id)?.name ?? L10n.text("前置代理已删除")
        case .node(let id, let name):
            guard let subscription = subscription(id) else { return L10n.text("前置订阅已删除") }
            return subscription.nodes.contains(where: { $0.name == name }) ? name : L10n.text("前置节点已失效：%@", name)
        case .custom: return L10n.text("自定义前置")
        }
    }

    func connectionPath(_ proxy: ProxySettings) -> String {
        proxy.upstream.map { L10n.text("%@ → %@ → 网站", upstreamName($0), proxy.name) }
            ?? L10n.text("%@ → 网站", proxy.name)
    }

    func testProxy(_ proxy: ProxySettings) {
        guard proxyTestTasks[proxy.id] == nil else { return }
        do {
            let records = try workspace.proxies.all()
            guard let current = records.first(where: { $0.id == proxy.id }) else { throw RepositoryError.notFound(proxy.id) }
            let chain = try ProxyChainBuilder.resolve(current, in: workspace, credentials: credentialStore)
            let password = chain == nil && current.username?.isEmpty == false ? try credentialStore.password(forKey: current.credentialKey) : nil
            if chain == nil, current.username?.isEmpty == false, password == nil { throw ProxyConnectionError.missingPassword }
            let tester = proxyTester
            proxyTests[current.id] = .running
            proxyTestTasks[current.id] = Task { @MainActor [weak self] in
                let outcome: ProxyTestState?
                do {
                    if let chain {
                        outcome = .success(try await ProxyConnectionTester.check(chain: chain, using: tester))
                    } else {
                        outcome = .success(try await tester(current, password))
                    }
                } catch is CancellationError {
                    outcome = nil
                } catch {
                    outcome = .failure(DisplayText.describe(error))
                }
                guard !Task.isCancelled, let self else { return }
                // 仅当前未取消的任务负责收尾；旧任务不能清掉后来启动的测试。
                defer { self.proxyTestTasks[current.id] = nil }
                // CLI 或其它窗口在测试中修改了出口或前置代理时，丢弃旧快照的结果。只读一次代理文件；
                // 前置直接与生成链路时捕获的快照比较，避免解析过程中刷新订阅后误用新节点作比较依据。
                // 不重新解析链路或读取钥匙串。
                let latest = try? self.workspace.proxies.all()
                guard latest?.first(where: { $0.id == current.id }) == current else {
                    self.proxyTests[current.id] = nil
                    return
                }
                if case .proxy(let entry) = chain?.upstream,
                   latest?.first(where: { $0.id == entry.id }) != entry {
                    self.proxyTests[current.id] = nil
                    return
                }
                if case .node(let subscriptionNode) = chain?.upstream, let id = current.upstream?.subscriptionID {
                    let latestNode = try? self.workspace.subscriptions.record(id: id)?.nodes.first {
                        $0.name == current.upstream?.nodeName
                    }
                    guard latestNode == subscriptionNode else {
                        self.proxyTests[current.id] = nil
                        return
                    }
                }
                self.proxyTests[current.id] = outcome
            }
        } catch {
            proxyTests[proxy.id] = .failure(DisplayText.describe(error))
        }
    }

    func cancelProxyTest(_ id: UUID) {
        proxyTestTasks.removeValue(forKey: id)?.cancel()
        proxyTests[id] = nil
    }

    func nodeTestState(subscriptionID: UUID, node: SubscriptionNode) -> ProxyTestState? {
        nodeTests[NodeTestKey(subscriptionID: subscriptionID, nodeID: node.id)]
    }

    func isTestingNodes(subscriptionID: UUID) -> Bool {
        nodeTests.contains { $0.key.subscriptionID == subscriptionID && ($0.value == .running || $0.value == .queued) }
    }

    /// 一次启动整批请求，完成一个就显示一个；打开节点选择器不会自动拨测。
    func testNodes(_ nodes: [SubscriptionNode], subscriptionID: UUID) {
        guard let current = try? workspace.subscriptions.record(id: subscriptionID) else { return }
        for node in nodes where current.nodes.contains(node) {
            let key = NodeTestKey(subscriptionID: subscriptionID, nodeID: node.id)
            guard nodeTests[key] != .running, nodeTests[key] != .queued else { continue }
            nodeTests[key] = .queued
            nodeTestQueue[subscriptionID, default: []].append(node)
        }
        startQueuedNodeTests()
    }

    func cancelNodeTests(subscriptionID: UUID) {
        nodeTestQueue[subscriptionID] = nil
        nodeTestRuns[subscriptionID] = nil
        // 等旧批次清理完再启动重试，避免连续取消累积后台辅助进程。
        nodeTestTasks[subscriptionID]?.cancel()
        nodeTests = nodeTests.filter {
            $0.key.subscriptionID != subscriptionID || ($0.value != .running && $0.value != .queued)
        }
        startQueuedNodeTests()
    }

    private func startQueuedNodeTests() {
        for subscriptionID in Array(nodeTestQueue.keys) where nodeTestTasks[subscriptionID] == nil {
            guard let nodes = nodeTestQueue.removeValue(forKey: subscriptionID), !nodes.isEmpty else { continue }
            let tester = nodeBatchTester
            let run = UUID()
            nodeTestRuns[subscriptionID] = run
            for node in nodes { nodeTests[NodeTestKey(subscriptionID: subscriptionID, nodeID: node.id)] = .running }
            nodeTestTasks[subscriptionID] = Task { @MainActor [weak self] in
                var failure: ProxyTestState?
                do {
                    try await tester(nodes) { [weak self] id, result in
                        await self?.receiveNodeTest(result, nodeID: id, nodes: nodes,
                                                    subscriptionID: subscriptionID, run: run)
                    }
                } catch is CancellationError { }
                catch { failure = .failure(DisplayText.describe(error)) }
                guard let self else { return }
                self.nodeTestTasks[subscriptionID] = nil
                if self.nodeTestRuns[subscriptionID] == run {
                    self.nodeTestRuns[subscriptionID] = nil
                    let latest = try? self.workspace.subscriptions.record(id: subscriptionID)
                    for node in nodes {
                        let key = NodeTestKey(subscriptionID: subscriptionID, nodeID: node.id)
                        if self.nodeTests[key] == .running {
                            self.nodeTests[key] = latest?.nodes.contains(node) == true ? failure : nil
                        }
                    }
                }
                self.startQueuedNodeTests()
            }
        }
    }

    private func receiveNodeTest(_ result: Result<ProxyConnectionResult, Error>, nodeID: UUID,
                                 nodes: [SubscriptionNode], subscriptionID: UUID, run: UUID) {
        guard nodeTestRuns[subscriptionID] == run, let node = nodes.first(where: { $0.id == nodeID }) else { return }
        let key = NodeTestKey(subscriptionID: subscriptionID, nodeID: nodeID)
        guard nodeTests[key] == .running else { return }
        // 刷新、删除或外部 CLI 修改后，旧节点的延迟不能覆盖新节点。
        let latest = try? workspace.subscriptions.record(id: subscriptionID)
        guard latest?.nodes.contains(node) == true else { nodeTests[key] = nil; return }
        switch result {
        case .success(let value): nodeTests[key] = .success(value)
        case .failure(let error): nodeTests[key] = .failure(DisplayText.describe(error))
        }
    }

    /// 空密码表示保留已有密码；关闭认证时清除本机凭据。
    func saveProxyValidated(_ draft: ProxySettings, password: String?, isNew: Bool) async throws {
        var checked = draft
        if case .custom(let json) = draft.upstream {
            let normalized = try await Task.detached { try CustomOutbound.checked(json) }.value
            checked.upstream = .custom(normalized)
        }
        try saveProxy(checked, password: password, isNew: isNew)
    }

    func saveProxy(_ draft: ProxySettings, password: String?, isNew: Bool) throws {
        var proxy = draft
        proxy.name = proxy.name.trimmingCharacters(in: .whitespacesAndNewlines)
        proxy.host = proxy.host.trimmingCharacters(in: .whitespacesAndNewlines)
        proxy.username = proxy.username?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !proxy.name.isEmpty else { throw ProxyManagementError.emptyName }
        if proxy.username?.isEmpty == true { throw ProxyManagementError.emptyUsername }
        let records = try workspace.proxies.all()
        _ = try workspace.validateProxyChain(proxy, among: records)
        let saved = isNew ? nil : records.first { $0.id == proxy.id }
        proxy.passwordRevision = saved?.passwordRevision
        if case .custom(let json) = proxy.upstream {
            proxy.upstream = .custom(try CustomOutbound.encoded(CustomOutbound.parse(json)))
        }
        if proxy.username != nil && password == nil {
            guard saved?.username != nil else { throw ProxyManagementError.missingPassword }
            try workspace.updateProxy(proxy)
        } else {
            let next = proxy.username == nil ? nil : password
            if next?.isEmpty == true { throw ProxyManagementError.missingPassword }
            let previous = try proxyPasswordBeforeEdit(for: proxy.credentialKey, replacement: next) {
                proxy.passwordRevision = UUID()
            }
            try withProxyPassword(next, previous: previous, key: proxy.credentialKey) {
                if isNew { try workspace.insertProxy(proxy) }
                else { try workspace.updateProxy(proxy) }
            }
        }
        cancelProxyTest(proxy.id)
        // 只改密码时记录不变，reload 看不出来；以它为前置的出口要在这里取消。
        for exit in proxies where exit.upstream?.proxyID == proxy.id { cancelProxyTest(exit.id) }
        reload()
        selection = .proxy(proxy.id)
    }

    /// 复制来源的密码只给同一协议、主机、端口和用户名使用；修改地址后必须自行输入。
    func profileProxyPassword(for values: ProfileEditorValues) throws -> String? {
        guard values.outboundKind == .proxy, values.proxySource == .currentEnvironment,
              !values.proxyUsername.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        if !values.proxyPassword.isEmpty { return values.proxyPassword }
        guard let source = values.copiedProxy, source.privateProxy == (try values.privateProxy()) else { return nil }
        guard let current = try workspace.proxies.record(id: source.id), current.upstream == nil,
              current.privateProxy == source.privateProxy else { throw ProfileQuickEditError.fieldChanged }
        guard let password = try credentialStore.password(forKey: current.credentialKey), !password.isEmpty else {
            throw ProxyManagementError.missingPassword
        }
        return password
    }

    func testPrivateProxy(_ proxy: ProfileProxy, password: String?, profileID: UUID?,
                          service: IPLookupService, apiKey: String) async throws -> ProxyConnectionResult {
        let settings = proxy.settings(for: profileID ?? UUID())
        try settings.validate()
        var password = password
        if proxy.username != nil, password == nil, let profileID,
           try workspace.profiles.record(id: profileID)?.privateProxy == proxy {
            password = try credentialStore.password(forKey: proxy.credentialKey(for: profileID))
        }
        if proxy.username != nil, password?.isEmpty != false { throw ProxyManagementError.missingPassword }
        return try await ProxyConnectionTester.check(proxy: settings, password: proxy.username == nil ? nil : password,
                                                     service: service, apiKey: apiKey)
    }

    func deleteProxy(_ proxy: ProxySettings) throws {
        // 使用最新磁盘记录，避免侧边栏尚未刷新时删除仍被环境引用的代理。
        let users = try workspace.profiles.all().filter { $0.proxyID == proxy.id }
        guard users.isEmpty else { throw ProxyManagementError.inUse(users.map(\.name)) }
        let exits = try workspace.proxies(usingProxyID: proxy.id)
        guard exits.isEmpty else { throw ProxyManagementError.usedAsUpstream(exits.map(\.name)) }
        let previous = try credentialStore.password(forKey: proxy.credentialKey)
        try withProxyPassword(nil, previous: previous, key: proxy.credentialKey) {
            // 初次检查后其它进程仍可能保存引用；必须在删除的同一把文件锁内重新检查。
            _ = try workspace.proxies.delete(id: proxy.id) { records in
                let exits = records.filter { $0.upstream?.proxyID == proxy.id }
                guard exits.isEmpty else { throw ProxyManagementError.usedAsUpstream(exits.map(\.name)) }
            }
        }
        cancelProxyTest(proxy.id)
        reload()
    }

    /// 未改动的私有代理直接保留原凭据，保存备注或切换查询渠道不依赖密码能否读出。
    private func withPrivateProxyPassword(_ password: String?, for id: UUID, from original: ProfileProxy?,
                                          to updated: ProfileProxy?, write: (ProfileProxy?) throws -> Void) throws {
        if original == updated && password == nil { return try write(updated) }
        let next = updated?.username == nil ? nil : password
        if updated?.username != nil, next?.isEmpty != false { throw ProxyManagementError.missingPassword }
        guard let source = original ?? updated else { return try write(updated) }
        var proxy = updated
        proxy?.passwordRevision = source.passwordRevision
        let key = source.credentialKey(for: id)
        let previous = try proxyPasswordBeforeEdit(for: key, replacement: next) {
            proxy?.passwordRevision = UUID()
        }
        try withProxyPassword(next, previous: previous, key: proxy?.credentialKey(for: id) ?? key) { try write(proxy) }
    }

    /// 换签后旧项可能只允许旧版本读取。用户明确填写新密码时换成本机新凭据，旧项留待迁移或清理。
    private func proxyPasswordBeforeEdit(for key: String, replacement: String?, renew: () -> Void) throws -> String? {
        do { return try credentialStore.password(forKey: key) }
        catch let error as CredentialStoreError where error.accessDenied && replacement?.isEmpty == false {
            renew()
            return nil
        }
    }

    /// 元数据保存失败时恢复原凭据，不能留下“旧配置 + 新密码”。
    private func withProxyPassword(_ password: String?, previous: String?, key: String, write: () throws -> Void) throws {
        func set(_ value: String?) throws {
            if let value { try credentialStore.setPassword(value, forKey: key) }
            else { try credentialStore.removePassword(forKey: key) }
        }
        if password != previous { try set(password) }
        do {
            try write()
        } catch {
            let writeError = error
            if password != previous {
                do { try set(previous) }
                catch { throw ProxyManagementError.credentialRollbackFailed }
            }
            throw writeError
        }
        if password != previous { proxyCredentialRevision += 1 }
    }

    var selectedProfile: Profile? {
        switch selection {
        case .profile(let id): return profile(id)
        case nil where profileList.checked.count == 1: return profileList.checked.first.flatMap(profile)
        default: return nil
        }
    }

    func openProfileEditor(_ id: UUID, focusing field: ProfileQuickField? = nil) {
        profileEditorFocus = field.map { $0 == .name ? .name : .notes }
        profileListRevealID = nil
        profileListScrollRequest = nil
        selection = .profile(id)
    }

    func openProfileNetworkEditor(_ id: UUID) {
        openProfileEditor(id)
        profileEditorFocus = .outbound
    }

    func showProfileList(focusing id: UUID? = nil, newlyCreated: Bool = false) {
        profileListRevealID = id
        profileListScrollRequest = newlyCreated ? id : nil
        selection = nil
    }

    func updateProfileField(_ field: ProfileQuickField, for profile: Profile, value: String) throws {
        if hasPendingEdits(profile.id) {
            openProfileEditor(profile.id, focusing: field)
            return
        }
        let key = field.keyPath
        // 锁内只修改本字段，其他窗口刚写入的配置和私有代理凭据都由原记录保留。
        do {
            try workspace.profiles.mutate(id: profile.id) { current in
                guard current[keyPath: key] == profile[keyPath: key] else {
                    throw ProfileQuickEditError.fieldChanged
                }
                current[keyPath: key] = value.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        } catch ProfileQuickEditError.fieldChanged {
            reload()
            throw ProfileQuickEditError.fieldChanged
        }
        reload()
        profileListRevealID = profile.id
    }

    func startNewProfile() {
        let currentModel = newProfileEditor.values.deviceModel
        let candidates = MacDeviceModel.presets.filter { $0.id != currentModel }
        newProfileEditor.values.deviceModel = (candidates.randomElement() ?? MacDeviceModel.randomPreset()).id
        selection = .newProfile
    }

    func finishNewProfile() {
        newProfileEditor = ProfileEditorState(original: nil)
    }

    func hasPendingEdits(_ id: UUID) -> Bool {
        guard let editor = profileEditors[id] else { return false }
        return editor.hasChanges || editor.isSaving
    }

    func canLaunch(_ profile: Profile) -> Bool {
        runState(profile.id) == .stopped && !purging.contains(profile.id) && !hasPendingEdits(profile.id)
    }

    private func recordRunnerFailure(_ profile: Profile, title: String, detail: String) {
        let failure = Message(title: title, detail: detail)
        runnerFailures[profile.id] = failure
        message = failure
    }

    func runState(_ id: UUID) -> RunState {
        if running.contains(id) { return .running }
        return starting.contains(id) ? .starting : .stopped
    }

    func proxyBinding(for profile: Profile) -> ProxyBinding {
        switch profile.outbound {
        case .direct(let bypass):
            return bypass ? .localDirect : .direct
        case .customSingbox:
            return .custom
        case .subscriptionNode(let subscriptionID, let name):
            guard let subscription = subscription(subscriptionID) else { return .missingNode(subscription: nil, node: name) }
            guard let node = subscription.nodes.first(where: { $0.name == name }) else {
                return .missingNode(subscription: subscription.name, node: name)
            }
            return .node(subscription, node)
        case .proxy(let id):
            return proxies.first { $0.id == id }.map(ProxyBinding.proxy) ?? .missing(id)
        case .privateProxy(let proxy):
            return .proxy(proxy.settings(for: profile.id))
        }
    }

    // MARK: - Runner

    func launch(_ profile: Profile) {
        guard requireSavedProfile(profile), canLaunch(profile) else { return }
        runnerFailures.removeValue(forKey: profile.id)
        starting.insert(profile.id)
        if let cleanup = orphanCleanupTask {
            // 清理持锁期间仍允许点击启动；异步等锁释放，避免 Runner 因竞争锁而启动失败。
            Task { [weak self] in
                await cleanup.value
                guard let self else { return }
                guard let current = self.profile(profile.id) else {
                    self.starting.remove(profile.id)
                    return
                }
                self.launchRunner(current)
            }
        } else {
            launchRunner(profile)
        }
    }

    private func launchRunner(_ profile: Profile) {
        // 清理等待期间仍可编辑配置，真正启动前再次检查草稿。
        guard requireSavedProfile(profile) else {
            starting.remove(profile.id)
            return
        }
        // Runner 找不到 sing-box 也会失败退出，这里先拦下来，提示更直接。
        let singbox = SingboxProcessManager.defaultExecutableURL
        if profile.requiresSingbox(hasUpstreamProxy: { proxy($0)?.upstream != nil }),
           !FileManager.default.isExecutableFile(atPath: singbox.path) {
            starting.remove(profile.id)
            recordRunnerFailure(profile, title: L10n.text("无法启动「%@」", profile.name),
                                detail: DisplayText.describe(SingboxProcessError.executableNotFound(singbox)))
            return
        }
        let logURL = workspace.runnerLogURL(for: profile.id)
        let logOffset = (try? FileManager.default.attributesOfItem(atPath: logURL.path)[.size] as? UInt64) ?? 0
        let spawner = FoundationProcessSpawner { [weak self] exit in
            Task { @MainActor in
                self?.runnerExited(profile, exit, logURL: logURL, logOffset: logOffset)
            }
        }
        do {
            var launchProfile = profile
            launchProfile.startupTabs = profile.managerStartupTabs
            try workspace.launch(launchProfile, launcher: RunnerLauncher(spawner: spawner, logDirectory: workspace.logsDirectory))
            starting.insert(profile.id)
            // 进程活着却一直没拿到锁（卡住）时，别让按钮永远停在"正在启动"。
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(15))
                self?.starting.remove(profile.id)
            }
        } catch {
            starting.remove(profile.id)
            recordRunnerFailure(profile, title: L10n.text("无法启动「%@」", profile.name), detail: DisplayText.describe(error))
        }
    }

    private func runnerExited(_ profile: Profile, _ exit: ProcessExit, logURL: URL, logOffset: UInt64) {
        starting.remove(profile.id)
        refreshRunningState()
        guard exit.isFailure else { return }
        let reason = exit.uncaughtSignal
            ? L10n.text("Runner 被信号 %lld 结束。", Int(exit.status))
            : L10n.text("Runner 退出码 %lld。", Int(exit.status))
        let detail = [reason, Self.logTail(logURL, from: logOffset), L10n.text("日志：%@", logURL.path)].compactMap { $0 }
        recordRunnerFailure(profile, title: L10n.text("「%@」启动失败或异常退出", profile.name), detail: detail.joined(separator: "\n\n"))
    }

    /// 只读本次启动后的末尾 64 KiB，避免异常退出时把整份日志搬进主线程。
    static func logTail(_ url: URL, from offset: UInt64, maxLines: Int = 12) -> String? {
        guard maxLines > 0, let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let limit: UInt64 = 64 * 1024
        guard let end = try? handle.seekToEnd(), end > offset else { return nil }
        let start = max(offset, end > limit ? end - limit : 0)
        guard (try? handle.seek(toOffset: start)) != nil,
              let data = try? handle.read(upToCount: Int(end - start)) else { return nil }
        // 截断点可能落在 UTF-8 字符中间；保留后面的有效文本，而不是丢掉全部诊断。
        var bytes = data[...]
        if start > offset, let newline = bytes.firstIndex(of: 0x0A) {
            bytes = bytes[bytes.index(after: newline)...]
        }
        let text = String(decoding: bytes, as: UTF8.self)
        let lines = text.split(separator: "\n").suffix(maxLines)
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    func bringToFront(_ profile: Profile) {
        guard let pid = workspace.runnerPID(profile.id),
              let app = NSRunningApplication(processIdentifier: pid) else { return }
        app.activate(options: [.activateAllWindows])
    }

    /// 和在 Runner 里按 ⌘Q 一样，正常退出、释放锁。
    func stop(_ profile: Profile) {
        guard let pid = workspace.runnerPID(profile.id), pid != getpid() else { return }
        if let app = NSRunningApplication(processIdentifier: pid), app.terminate() {
            requestedStops.insert(profile.id)
            return
        }
        if kill(pid, SIGTERM) != 0 && errno != ESRCH {
            let detail = String(cString: strerror(errno))
            recordRunnerFailure(profile, title: L10n.text("无法结束「%@」", profile.name), detail: detail)
        }
    }

    // MARK: - profile

    func validatedProfileOutbound(_ outbound: Profile.Outbound,
                                  executableURL: URL = SingboxProcessManager.defaultExecutableURL) async throws -> Profile.Outbound {
        switch outbound {
        case .customSingbox(let json):
            return try await Task.detached {
                .customSingbox(try CustomOutbound.checked(json, executableURL: executableURL))
            }.value
        case .proxy(let id):
            do {
                let proxies = try workspace.proxies.all()
                guard let proxy = proxies.first(where: { $0.id == id }) else { throw RepositoryError.notFound(id) }
                _ = try workspace.validateProxyChain(proxy, among: proxies)
            } catch {
                throw ProfileEditorError.field(.proxy, DisplayText.describe(error))
            }
        case .subscriptionNode(let id, let name):
            guard let subscription = try workspace.subscriptions.record(id: id) else {
                throw ProfileEditorError.field(.subscription, DisplayText.describe(WorkspaceError.subscriptionNotFound(id)))
            }
            guard subscription.nodes.contains(where: { $0.name == name }) else {
                let missing = WorkspaceError.nodeNotFound(subscription: subscription.name, node: name)
                throw ProfileEditorError.field(.node, DisplayText.describe(missing))
            }
        case .privateProxy(let proxy):
            try proxy.settings(for: UUID()).validate()
        case .direct: break
        }
        return outbound
    }

    /// 校验期间不修改磁盘记录；失败时旧配置仍然完整保留。
    func saveValidated(_ profile: Profile, isNew: Bool, executableURL: URL = SingboxProcessManager.defaultExecutableURL,
                       expectedProfile: Profile? = nil, selectSavedProfile: Bool = true,
                       privateProxyPassword: String? = nil,
                       pendingCookieImport: PendingCookieImport? = nil, creating: ProfileOrganization = .init(),
                       accountSecrets: [UUID: String] = [:]) async throws {
        try profile.validate()
        var checkedProfile = profile
        checkedProfile.setOutbound(try await validatedProfileOutbound(profile.outbound, executableURL: executableURL))
        try save(checkedProfile, isNew: isNew, selectSavedProfile: selectSavedProfile,
                 privateProxyPassword: privateProxyPassword, pendingCookieImport: pendingCookieImport,
                 expectedProfile: expectedProfile, creating: creating, accountSecrets: accountSecrets)
    }

    func save(_ profile: Profile, isNew: Bool, selectSavedProfile: Bool = true,
              privateProxyPassword: String? = nil,
              pendingCookieImport: PendingCookieImport? = nil, expectedProfile: Profile? = nil,
                        creating: ProfileOrganization = .init(), accountSecrets: [UUID: String] = [:]) throws {
        try persistProfile(profile, isNew: isNew, privateProxyPassword: privateProxyPassword,
                           pendingCookieImport: pendingCookieImport, expectedProfile: expectedProfile, creating: creating, accountSecrets: accountSecrets)
        reload()
        if selectSavedProfile { selection = .profile(profile.id) }
    }

    func persistProfile(_ profile: Profile, isNew: Bool, privateProxyPassword: String?,
                        pendingCookieImport: PendingCookieImport? = nil, expectedProfile: Profile? = nil,
                        creating: ProfileOrganization = .init(), accountSecrets: [UUID: String] = [:]) throws {
        let previousProfile = isNew ? nil : try workspace.profiles.record(id: profile.id)
        if let expectedProfile, previousProfile != expectedProfile { throw ProfileEditorError.changedExternally }
        try withPrivateProxyPassword(privateProxyPassword, for: profile.id,
                                     from: previousProfile?.privateProxy, to: profile.privateProxy) { proxy in
            var profile = profile
            profile.privateProxy?.passwordRevision = proxy?.passwordRevision
            if let pendingCookieImport {
                try workspace.pendingCookieImports.stage(pendingCookieImport, for: profile.id)
            }
            do {
                if creating != .init() || !profile.accounts.isEmpty || previousProfile?.accounts.isEmpty == false {
                    if !isNew, previousProfile == nil { throw RepositoryError.notFound(profile.id) }
                    try workspace.profiles.saveProfiles([profile], replacing: isNew ? nil : previousProfile, creating: creating,
                                                      accountSecrets: accountSecrets, credentials: credentialStore)
                } else if isNew {
                    try workspace.profiles.insert(profile)
                } else {
                    try workspace.profiles.update(profile) { records in
                        if let expectedProfile, records.first(where: { $0.id == profile.id }) != expectedProfile {
                            throw ProfileEditorError.changedExternally
                        }
                    }
                }
            } catch {
                if pendingCookieImport != nil { try? workspace.pendingCookieImports.remove(for: profile.id) }
                throw error
            }
        }
    }

    func credentialPreview(for key: String) async throws -> String? {
        try await credentialStore.previewPassword(forKey: key)
    }

    func migrateAccountPassword(_ password: String, profileID: UUID, accountID: UUID, reference: UUID) throws {
        guard !password.isEmpty else { return }
        var migrated = false
        try workspace.profiles.mutate(id: profileID, credentials: credentialStore) { profile in
            guard let index = profile.accounts.firstIndex(where: { $0.id == accountID }),
                  profile.accounts[index].password == nil,
                  profile.accounts[index].passwordReference == reference else { return }
            profile.accounts[index].password = password
            profile.accounts[index].passwordReference = nil
            migrated = true
        }
        if migrated { reload() }
    }

    private func scheduleAccountPasswordMigration(in profiles: [Profile]) {
        guard accountPasswordMigrationTask == nil,
              profiles.contains(where: { $0.accounts.contains { $0.password == nil && $0.passwordReference != nil } }) else { return }
        accountPasswordMigrationTask = Task { [weak self] in
            await self?.performLegacyAccountPasswordMigration()
            self?.accountPasswordMigrationTask = nil
        }
    }

    func migrateLegacyAccountPasswords() async {
        if let accountPasswordMigrationTask {
            await accountPasswordMigrationTask.value
        } else {
            await performLegacyAccountPasswordMigration()
        }
    }

    private func performLegacyAccountPasswordMigration() async {
        guard let profiles = try? workspace.profiles.all() else { return }
        for profile in profiles {
            for account in profile.accounts where account.password == nil {
                guard let reference = account.passwordReference, !Task.isCancelled else { continue }
                do {
                    guard let password = try await credentialPreview(for: ProfilePlatformAccount.credentialKey(for: reference)),
                          !Task.isCancelled else { continue }
                    try migrateAccountPassword(password, profileID: profile.id, accountID: account.id, reference: reference)
                } catch {
                    // Locked legacy items stay intact; a later manager reload retries silently.
                }
            }
        }
    }

    func updateProfileAccounts(for original: Profile, values: ProfileEditorValues) throws {
        guard !hasPendingEdits(original.id) else { throw ProfileQuickEditError.fieldChanged }
        var updated = original
        try values.applyAccountsAndTabs(to: &updated)
        guard updated != original else { return }
        defer { reload() }
        try workspace.profiles.mutate(id: original.id, accountSecrets: values.accountSecrets, credentials: credentialStore) { latest in
            guard latest.accounts == original.accounts, latest.managerStartupTabs == original.managerStartupTabs else {
                throw ProfileQuickEditError.fieldChanged
            }
            latest.accounts = updated.accounts
            latest.managerStartupTabs = updated.managerStartupTabs
        }
        profileListRevealID = original.id
    }

    /// 快捷编辑只替换出站，保留其他窗口在弹窗打开后写入的名称、备注等字段。
    func updateProfileProxy(for original: Profile, values: ProfileEditorValues,
                            executableURL: URL = SingboxProcessManager.defaultExecutableURL) async throws {
        let outbound = try await validatedProfileOutbound(values.outbound(), executableURL: executableURL)
        guard !hasPendingEdits(original.id) else {
            openProfileNetworkEditor(original.id)
            throw ProfileQuickEditError.fieldChanged
        }
        let replacement: ProfileProxy?
        if case .privateProxy(let proxy) = outbound { replacement = proxy } else { replacement = nil }
        let password = try profileProxyPassword(for: values)
        do {
            try withPrivateProxyPassword(password, for: original.id, from: original.privateProxy, to: replacement) { proxy in
                try workspace.profiles.mutate(id: original.id) { latest in
                    guard latest.outbound == original.outbound, latest.ipLookupService == original.ipLookupService else {
                        throw ProfileQuickEditError.fieldChanged
                    }
                    latest.setOutbound(proxy.map(Profile.Outbound.privateProxy) ?? outbound)
                    latest.ipLookupService = values.ipLookupService
                    if case .direct = outbound {
                        // 直连环境不能保留「跟随代理」的语言、时区模式。
                        latest.followProxyLanguages = false
                        latest.followProxyTimeZone = false
                    }
                }
            }
        } catch {
            reload()
            throw error
        }
        reload()
        profileListRevealID = original.id
    }

    /// 复制环境：设置全部照抄、换新 ID，名字加「副本」后缀；网站数据（Cookie、登录状态）不复制。
    @discardableResult
    func duplicate(_ profile: Profile) -> Profile? {
        guard requireSavedProfile(profile) else { return nil }
        let name = Profile.duplicateName(for: profile.name, existing: Set(profiles.map(\.name)))
        let copy = profile.duplicated(name: name)
        do {
            let password = try profile.privateProxy.flatMap { proxy in
                proxy.username == nil ? nil : try credentialStore.password(forKey: proxy.credentialKey(for: profile.id))
            }
            try save(copy, isNew: true, selectSavedProfile: false, privateProxyPassword: password)
            showProfileList(focusing: copy.id, newlyCreated: true)
        } catch {
            report(L10n.text("复制「%@」失败", profile.name), error)
            return nil
        }
        return copy
    }

    /// 先清数据再删记录：清除失败时记录还在，可以重试（与命令行 `profile delete --purge-data` 一致）。
    func delete(_ profile: Profile, purgeData: Bool) {
        delete([profile], purgeData: purgeData)
    }

    func delete(_ profiles: [Profile], purgeData: Bool) {
        let ids = profiles.map(\.id)
        guard !profiles.isEmpty, Set(ids).count == ids.count,
              profiles.allSatisfy({ runState($0.id) == .stopped && !purging.contains($0.id) && !deletingProfiles.contains($0.id) }) else { return }
        deletingProfiles.formUnion(ids)
        Task {
            defer { deletingProfiles.subtract(ids) }
            var failures: [(Profile, Error)] = []
            var credentialCleanupFailures: [(Profile, Error)] = []
            for profile in profiles {
                do {
                    if let error = try await removeProfile(profile, purgeData: purgeData) {
                        credentialCleanupFailures.append((profile, error))
                    }
                } catch {
                    failures.append((profile, error))
                }
            }
            reload()
            if failures.count == 1, let failure = failures.first {
                report(L10n.text("删除「%@」失败", failure.0.name), failure.1)
            } else if !failures.isEmpty {
                message = Message(title: L10n.text("部分环境删除失败"), detail: failures.map {
                    L10n.text("%@：%@", $0.0.name, DisplayText.describe($0.1))
                }.joined(separator: "\n"))
            } else if !credentialCleanupFailures.isEmpty {
                message = Message(title: L10n.text("环境已删除，但凭据清理失败"), detail: credentialCleanupFailures.map {
                    L10n.text("%@：%@", $0.0.name, DisplayText.describe($0.1))
                }.joined(separator: "\n"))
            }
        }
    }

    private func removeProfile(_ profile: Profile, purgeData: Bool) async throws -> Error? {
        let lock = try cookieLock(for: profile)
        defer { lock.release() }
        if purgeData, profile.mode == .persistent {
            purging.insert(profile.id)
            defer { purging.remove(profile.id) }
            try await DataStoreManager().removePersistentData(for: profile.id)
        }
        try workspace.profiles.delete(id: profile.id, credentials: credentialStore,
                                      allowingInaccessibleCredentialRemoval: true)
        workspace.removeRunnerArtifacts(for: profile.id)
        guard let proxy = profile.privateProxy, proxy.username != nil else { return nil }
        do {
            try credentialStore.removePassword(forKey: proxy.credentialKey(for: profile.id))
            proxyCredentialRevision += 1
            return nil
        } catch {
            return error
        }
    }

    func purgeData(_ profile: Profile) {
        guard profile.mode == .persistent, runState(profile.id) == .stopped, !purging.contains(profile.id) else { return }
        Task {
            do {
                let lock = try cookieLock(for: profile)
                defer { lock.release() }
                purging.insert(profile.id)
                defer { purging.remove(profile.id) }
                try await DataStoreManager().removePersistentData(for: profile.id)
                try? FileManager.default.removeItem(at: workspace.historyURL(for: profile.id))
                try workspace.pendingCookieImports.remove(for: profile.id)
                message = Message(title: L10n.text("已清理「%@」", profile.name), detail: L10n.text("Cookie、登录状态、本地存储、缓存和浏览历史都已删除，环境配置保留。"))
            } catch {
                report(L10n.text("清理「%@」的数据失败", profile.name), error)
            }
        }
    }

    func importCookies(from raw: String, for profile: Profile) async throws -> CookieImportResult {
        guard profile.mode == .persistent else { throw ProfileCookieError.unavailable }
        let result = try CookieImportParser.parse(raw)
        let snapshot = try await loadCookies(for: profile)
        var draft = ProfileCookieDraft(snapshot)
        draft.merge(result.cookies)
        try await saveWithCookies(draft, for: profile, saveMetadata: {})
        return result
    }

    // MARK: - 订阅

    /// 与命令行 `sub add` 一致：订阅网址先拉取成功再保存；直接粘贴的节点链接先解析成功，原文存成本机文件，订阅地址指向它。
    /// 混着不支持的协议时导入其余节点，并提示跳过了哪些。
    func addSubscription(name: String, input: String) async throws {
        let id = UUID()
        let url: URL
        let result: SubscriptionParseResult
        if let remote = InlineSubscription.subscriptionURL(from: input) {
            url = remote
            result = try await SubscriptionFetcher().fetchResult(from: remote)
        } else {
            let stored = try InlineSubscription.store(input, id: id, in: workspace.root)
            url = stored.url
            result = stored.result
        }
        let subscription = Subscription(id: id, name: name, url: url, updatedAt: Date(), nodes: result.nodes)
        do {
            try workspace.subscriptions.insert(subscription)
        } catch {
            InlineSubscription.remove(url, in: workspace.root)
            throw error
        }
        reload()
        selection = .subscription(subscription.id)
        if result.skippedCount > 0 {
            message = Message(title: L10n.text("已添加「%@」", name), detail: DisplayText.importSummary(result))
        }
    }

    /// 只改显示名称：订阅来源、已缓存的节点和环境绑定（按订阅 ID 引用）都不动，刷新订阅也只替换节点，所以新名称会一直保留。
    @discardableResult
    func renameSubscription(_ subscription: Subscription, to newName: String) throws -> String {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        try workspace.subscriptions.mutate(id: subscription.id) { $0.name = trimmed }
        reload()
        return trimmed
    }

    /// 订阅是不是直接粘贴的节点链接（保存在本机）。
    func isInline(_ subscription: Subscription) -> Bool {
        InlineSubscription.isInline(subscription.url, in: workspace.root)
    }

    func refresh(_ subscription: Subscription) {
        guard !refreshing.contains(subscription.id) else { return }
        refreshing.insert(subscription.id)
        Task {
            defer { refreshing.remove(subscription.id) }
            do {
                let result = try await SubscriptionFetcher().fetchResult(from: subscription.url)
                let nodes = result.nodes
                // 拉取期间记录可能在别处被改动或删除：以文件里的最新记录为准，只换节点。
                guard var latest = try workspace.subscriptions.record(id: subscription.id) else { return }
                // 订阅这次返回的内容里没有节点（服务器偶尔返回空内容）：不拿空列表覆盖已有节点，否则绑定它们的环境全部失效。
                if nodes.isEmpty, !latest.nodes.isEmpty {
                    message = Message(title: L10n.text("刷新「%@」没有拿到节点", subscription.name),
                                      detail: L10n.text("订阅这次返回的内容里没有可用节点，保留原来的 %lld 个节点。", latest.nodes.count))
                    return
                }
                latest.nodes = nodes
                latest.updatedAt = Date()
                try workspace.subscriptions.update(latest)
                reload()
                if result.skippedCount > 0 {
                    message = Message(title: L10n.text("已更新「%@」", latest.name), detail: DisplayText.importSummary(result))
                }
            } catch {
                report(L10n.text("刷新「%@」失败", subscription.name), error)
            }
        }
    }

    func refreshAllSubscriptions() {
        subscriptions.forEach(refresh)
    }

    func delete(_ subscription: Subscription) {
        do {
            let users = try workspace.profiles.all().filter { $0.subscriptionID == subscription.id }
            let exits = try workspace.proxies(usingSubscriptionID: subscription.id)
            guard users.isEmpty, exits.isEmpty else {
                message = Message(
                    title: L10n.text("订阅「%@」还在使用", subscription.name),
                    detail: L10n.text("以下环境或代理仍引用此订阅：%@。请先更换出站或前置连接。",
                                      (users.map(\.name) + exits.map(\.name)).joined(separator: L10n.text("、")))
                )
                return
            }
            try workspace.subscriptions.delete(id: subscription.id)
            InlineSubscription.remove(subscription.url, in: workspace.root)
            reload()
        } catch {
            report(L10n.text("删除订阅「%@」失败", subscription.name), error)
        }
    }

    // MARK: - 扩展

    func reloadExtensions() {
        do {
            let records = try workspace.extensionRecords()
            if records != extensions { extensions = records }
        } catch {
            extensions = []
            report(L10n.text("读取扩展失败"), error)
        }
    }

    func prepareExtension(from source: URL, replacing record: SafarierExtensionRecord? = nil) async {
        guard !processingExtension, sheet == nil else { return }
        processingExtension = true
        defer { processingExtension = false }
        do {
            let package = try await Task.detached(priority: .userInitiated) { [workspace] in
                try workspace.prepareExtension(from: source, replacing: record)
            }.value
            guard selection == .extensions, sheet == nil else { return }
            sheet = .installExtension(package)
        } catch {
            report(L10n.text("读取扩展失败"), error)
        }
    }

    func installExtension(_ package: ExtensionPackage) async {
        guard !processingExtension else { return }
        processingExtension = true
        sheet = nil
        defer { processingExtension = false }
        do {
            _ = try await Task.detached(priority: .userInitiated) { [workspace] in
                try workspace.installExtension(package)
            }.value
        } catch let error as ExtensionPackage.CleanupError {
            report(L10n.text("清理旧扩展文件失败"), error.underlying)
        } catch {
            report(L10n.text("安装扩展失败"), error)
        }
        reloadExtensions()
    }

    func setExtensionEnabled(_ enabled: Bool, for record: SafarierExtensionRecord) {
        do { try workspace.setExtensionEnabled(enabled, for: record) }
        catch { report(L10n.text("保存扩展设置失败"), error) }
        reloadExtensions()
    }

    func delete(_ record: SafarierExtensionRecord) {
        do {
            try workspace.removeExtension(record)
            cleanUpExtensionPackages()
        } catch {
            report(L10n.text("删除扩展失败"), error)
        }
        reloadExtensions()
    }

    private func cleanUpExtensionPackages() {
        Task {
            do {
                try await Task.detached(priority: .utility) { [workspace] in
                    try workspace.cleanUpUnusedExtensionPackages()
                }.value
            } catch {
                report(L10n.text("清理旧扩展文件失败"), error)
            }
        }
    }

    private func report(_ title: String, _ error: Error) {
        message = Message(title: title, detail: DisplayText.describe(error))
    }
}
