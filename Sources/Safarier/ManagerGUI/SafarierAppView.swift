import SwiftUI
import SafarierCore

/// 管理器的模块导航、工作区和共享弹窗。
struct SafarierAppView: View {
    @ObservedObject var model: ManagerModel

    var body: some View {
        NavigationSplitView {
            ManagerSidebar(model: model)
                .navigationSplitViewColumnWidth(min: 160, ideal: 178, max: 220)
        } detail: {
            detail
        }
        .sheet(item: $model.sheet) { sheet in
            switch sheet {
            case .newSubscription: SubscriptionEditorView(model: model)
            case .renameSubscription(let subscription): SubscriptionRenameView(model: model, subscription: subscription)
            case .newProxy: ProxyEditorView(model: model, original: nil)
            case .editProxy(let proxy): ProxyEditorView(model: model, original: proxy)
            case .importCookies(let profile): CookieImportView(model: model, profile: profile)
            case .installExtension(let package): ExtensionInstallView(model: model, package: package)
            }
        }
        .confirmationDialog(
            confirmationTitle,
            isPresented: Binding(get: { model.confirmation != nil }, set: { if !$0 { model.confirmation = nil } }),
            presenting: model.confirmation,
            actions: confirmationActions,
            message: confirmationMessage
        )
        .alert(
            model.message?.title ?? "",
            isPresented: Binding(get: { model.message != nil }, set: { if !$0 { model.message = nil } }),
            presenting: model.message,
            actions: { _ in Button("好") {} },
            message: { Text($0.detail) }
        )
        .onAppear { model.startMonitoring() }
    }

    @ViewBuilder
    private var detail: some View {
        switch model.selection {
        case .bulkProfiles:
            BulkProfileCreationView(model: model, batch: model.bulkProfiles, editor: model.bulkProfiles.editor)
        case .newProfile:
            ProfileEditorView(model: model, editor: model.newProfileEditor).id("new-profile")
        case .profile(let id):
            if let profile = model.profile(id) {
                ProfileEditorView(model: model, editor: model.editor(for: profile)).id(id)
            }
        case .proxy(let id):
            if let proxy = model.proxy(id) {
                VStack(alignment: .leading, spacing: 0) {
                    Button { model.selection = .proxies } label: { Label("代理管理", systemImage: "chevron.left") }
                        .buttonStyle(.borderless).padding()
                    ProxyDetailView(model: model, proxy: proxy)
                }
            }
        case .subscription(let id):
            if let subscription = model.subscription(id) {
                VStack(alignment: .leading, spacing: 0) {
                    Button { model.selection = .subscriptions } label: { Label("订阅管理", systemImage: "chevron.left") }
                        .buttonStyle(.borderless).padding()
                    SubscriptionDetailView(model: model, subscription: subscription)
                }
            }
        case .proxies, .subscriptions:
            resourceList
        case .extensions:
            ExtensionManagementView(model: model)
        case nil:
            ProfileManagementView(model: model)
        }
    }

    private var resourceList: some View {
        let proxies = model.selection == .proxies
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(proxies ? L10n.text("代理管理") : L10n.text("订阅管理")).font(.title2.bold())
                Spacer()
                Button(proxies ? L10n.text("添加代理…") : L10n.text("添加订阅…")) {
                    model.sheet = proxies ? .newProxy : .newSubscription
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(20)
            Divider()
            List {
                if proxies {
                    ForEach(model.proxies) { proxy in
                        Button { model.selection = .proxy(proxy.id) } label: {
                            ProxyRow(proxy: proxy, testState: model.proxyTests[proxy.id])
                                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        }
                    }
                } else {
                    ForEach(model.subscriptions) { subscription in
                        Button { model.selection = .subscription(subscription.id) } label: {
                            SubscriptionRow(subscription: subscription, refreshing: model.refreshing.contains(subscription.id))
                                .contentShape(Rectangle())
                        }
                    }
                }
            }
            .buttonStyle(.plain)
            .overlay {
                if proxies && model.proxies.isEmpty { ContentUnavailableView("还没有代理", systemImage: "network") }
                if !proxies && model.subscriptions.isEmpty { ContentUnavailableView("还没有订阅", systemImage: "antenna.radiowaves.left.and.right") }
            }
        }
    }

    // MARK: - 确认框

    private var confirmationTitle: String {
        switch model.confirmation {
        case .deleteProfile(let profile): return L10n.text("删除环境「%@」？", profile.name)
        case .deleteProfiles(let profiles): return L10n.text("删除已选 %lld 个环境？", profiles.count)
        case .purgeProfile(let profile): return L10n.text("清理「%@」的沙盒数据？", profile.name)
        case .deleteSubscription(let subscription): return L10n.text("删除订阅「%@」？", subscription.name)
        case .deleteProxy(let proxy): return L10n.text("删除代理「%@」？", proxy.name)
        case .deleteExtension(let record): return L10n.text("删除扩展「%@」%@？", record.name, record.version)
        case nil: return ""
        }
    }

    @ViewBuilder
    private func confirmationActions(_ confirmation: ManagerModel.Confirmation) -> some View {
        switch confirmation {
        case .deleteProfile(let profile):
            if profile.mode == .persistent {
                Button("删除并清除网站数据", role: .destructive) { model.delete(profile, purgeData: true) }
                Button("只删除环境，保留数据") { model.delete(profile, purgeData: false) }
            } else {
                Button("删除", role: .destructive) { model.delete(profile, purgeData: false) }
            }
        case .deleteProfiles(let profiles):
            if profiles.contains(where: { $0.mode == .persistent }) {
                Button("删除并清除网站数据", role: .destructive) { model.delete(profiles, purgeData: true) }
                Button("只删除环境，保留数据") { model.delete(profiles, purgeData: false) }
            } else {
                Button("删除", role: .destructive) { model.delete(profiles, purgeData: false) }
            }
        case .purgeProfile(let profile):
            Button("清理", role: .destructive) { model.purgeData(profile) }
        case .deleteSubscription(let subscription):
            Button("删除", role: .destructive) { model.delete(subscription) }
        case .deleteExtension(let record):
            Button("删除", role: .destructive) { model.delete(record) }
        case .deleteProxy(let proxy):
            Button("删除", role: .destructive) {
                do { try model.deleteProxy(proxy) }
                catch { model.message = .init(title: L10n.text("删除代理失败"), detail: DisplayText.describe(error)) }
            }
        }
        Button("取消", role: .cancel) {}
    }

    private func confirmationMessage(_ confirmation: ManagerModel.Confirmation) -> some View {
        switch confirmation {
        case .deleteProfile(let profile):
            return Text(L10n.text(profile.mode == .persistent
                ? "环境配置会被删除。网站数据（Cookie、登录状态、缓存）可以一起清除，也可以留在磁盘上。"
                : "临时环境没有保存在磁盘上的网站数据。"))
        case .deleteProfiles(let profiles):
            return Text(L10n.text(profiles.contains(where: { $0.mode == .persistent })
                ? "环境配置会被删除。网站数据（Cookie、登录状态、缓存）可以一起清除，也可以留在磁盘上。"
                : "临时环境没有保存在磁盘上的网站数据。"))
        case .purgeProfile:
            return Text("会删除这个环境的 Cookie、登录状态、本地存储和缓存，环境配置保留。此操作不能撤销。")
        case .deleteSubscription:
            return Text("只删除本地保存的订阅链接和节点缓存。")
        case .deleteExtension:
            return Text("将从所有环境移除此扩展并删除本机安装文件。")
        case .deleteProxy:
            return Text("删除代理配置及本机保存的密码。被环境或其他代理引用的代理不能删除。")
        }
    }
}

// MARK: - 侧边栏

struct ManagerSidebar: View {
    @ObservedObject var model: ManagerModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 1) {
                Button { model.startNewProfile() } label: {
                    Label("新建环境", systemImage: "plus").frame(maxWidth: .infinity, minHeight: 32)
                        .contentShape(Rectangle())
                }
                Divider().frame(height: 20).overlay(.white.opacity(0.35))
                Button { model.selection = .bulkProfiles } label: {
                    Image(systemName: "chevron.down").frame(width: 30, height: 32).contentShape(Rectangle())
                }
                .help("批量创建环境").accessibilityLabel("批量创建环境")
            }
            .buttonStyle(.plain).foregroundStyle(.white)
            .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 7))
            .padding(.bottom, 16)
            navigation("环境管理", icon: "rectangle.stack", target: nil, active: isProfilePage)
            navigation("扩展管理", icon: "puzzlepiece.extension", target: .extensions, active: model.selection == .extensions)
            Spacer()
        }
        .padding(12)
        .navigationTitle(L10n.applicationName)
    }

    private var isProfilePage: Bool {
        switch model.selection { case nil, .profile, .newProfile, .bulkProfiles: return true; default: return false }
    }

    private func navigation(_ title: LocalizedStringKey, icon: String, target: ManagerModel.Selection?, active: Bool) -> some View {
        Button { model.selection = target } label: {
            Label(title, systemImage: icon)
                .fontWeight(active ? .semibold : .regular)
                .padding(.horizontal, 10)
                .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                .background(active ? Color.accentColor.opacity(0.13) : .clear, in: RoundedRectangle(cornerRadius: 7))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct SubscriptionRow: View {
    let subscription: Subscription
    let refreshing: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "antenna.radiowaves.left.and.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color.indigo.gradient))
            VStack(alignment: .leading, spacing: 3) {
                Text(subscription.name).fontWeight(.medium).lineLimit(1)
                Text(L10n.text("%lld 个节点", subscription.nodes.count))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if refreshing {
                ProgressView().controlSize(.small)
            }
        }
        .padding(.vertical, 3)
    }
}

// MARK: - 小部件

struct ModeBadge: View {
    let mode: ProfileMode

    var body: some View {
        let color: Color = mode == .persistent ? .blue : .orange
        Text(DisplayText.mode(mode))
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .foregroundStyle(color)
            .background(Capsule().fill(color.opacity(0.15)))
    }
}

struct ProtocolBadge: View {
    let type: SubscriptionNodeType

    var body: some View {
        let color = DisplayText.nodeColor(type)
        Text(DisplayText.nodeType(type))
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .foregroundStyle(color)
            .background(Capsule().fill(color.opacity(0.15)))
    }
}

struct CompactLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 3) {
            configuration.icon
            configuration.title
        }
    }
}
