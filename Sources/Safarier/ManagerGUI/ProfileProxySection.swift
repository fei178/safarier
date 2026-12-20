import SwiftUI
import SafarierCore
import SafarierNetwork

extension ProxySettings {
    var privateProxy: ProfileProxy {
        ProfileProxy(kind: kind, host: host, port: port, username: username)
    }
}

struct ProfileProxySection: View {
    @ObservedObject var model: ManagerModel
    @ObservedObject var editor: ProfileEditorState
    var focusedField: FocusState<ProfileEditorField?>.Binding
    var inSheet = false
    private var original: Profile? { editor.original }

    @State private var showNodePicker = false
    @State private var showTypePicker = false
    @State private var showServicePicker = false
    @State private var lastManualKind: ProfileEditorView.OutboundKind?
    @State private var proxyTestTask: Task<Void, Never>?
    @State private var proxyTestState: ManagerModel.ProxyTestState?
    @State private var showLookupKey = false
    @State private var lookupKey = ""
    @State private var jsonCheckTask: Task<Void, Never>?
    @State private var jsonCheckResult: Result<Void, Error>?

    var body: some View {
        Group {
            if inSheet {
                fields
            } else {
                ProfileFormSection {
                    fields
                } header: { Text("网络") } footer: { ProfileFormHelp(text: outboundFooter) }
            }
        }
        .onChange(of: editor.values.subscriptionID) {
            if let nodes = selectedSubscription?.nodes, nodes.count == 1 {
                editor.values.nodeName = nodes[0].name
            } else if let name = editor.values.nodeName, selectedSubscription?.nodes.contains(where: { $0.name == name }) != true {
                editor.values.nodeName = nil
            }
        }
    }

    private var fields: some View {
        VStack(alignment: .leading, spacing: 21) {
            ProxyFormRow("代理方式") {
                methodTabs
            }.id(ProfileEditorField.outbound)
            switch editor.values.outboundKind {
            case .direct, .proxy:
                if editor.values.outboundKind == .proxy && editor.values.proxySource == .saved {
                    savedProxyPicker
                } else {
                    customProxyFields
                }
            case .custom:
                CustomOutboundJSONEditor(json: $editor.values.customJSON, profileFocus: focusedField)
                    .id(ProfileEditorField.json)
                fieldError(.json)
                HStack {
                    Button("校验配置") { checkCustomJSON() }.disabled(jsonCheckTask != nil)
                    if jsonCheckTask != nil { ProgressView().controlSize(.small) }
                    switch jsonCheckResult {
                    case .success:
                        Label("配置校验通过", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    case .failure(let error):
                        Text(DisplayText.describe(error)).foregroundStyle(.red)
                    case nil: EmptyView()
                    }
                }
                .onChange(of: editor.values.customJSON) { clearJSONCheck() }
                .onDisappear { clearJSONCheck() }
            case .node:
                ProxyFormRow("订阅") {
                    ProfileChoicePicker(title: L10n.text("选择订阅"), choices: model.subscriptions.map {
                        ProfileChoice(id: $0.id, title: $0.name, detail: L10n.text("%lld 个节点", $0.nodes.count))
                    }, selection: editor.values.subscriptionID,
                                        clearSelection: { editor.values.subscriptionID = nil }) { editor.values.subscriptionID = $0 }
                }.id(ProfileEditorField.subscription)
                fieldError(.subscription)
                ProxyFormRow("节点") {
                    Button { showNodePicker = true } label: {
                        HStack(spacing: 6) {
                            if let node = selectedNode {
                                Text(node.name).lineLimit(1)
                                ProtocolBadge(type: node.type)
                            } else {
                                Text(editor.values.nodeName.map { L10n.text("「%@」已不在订阅里", $0) } ?? L10n.text("选择节点…"))
                            }
                            Image(systemName: "chevron.up.chevron.down").font(.caption)
                        }
                    }
                    .disabled(selectedSubscription == nil)
                    .popover(isPresented: $showNodePicker, arrowEdge: .trailing) {
                        NodePickerView(model: model, subscriptionID: selectedSubscription?.id, nodes: selectedSubscription?.nodes ?? [], selection: editor.values.nodeName) { name in
                            editor.values.nodeName = name
                            showNodePicker = false
                        }
                    }
                }.id(ProfileEditorField.node)
                fieldError(.node)
                if let subscription = selectedSubscription, let node = selectedNode {
                    let state = model.nodeTestState(subscriptionID: subscription.id, node: node)
                    HStack {
                        Button("检查网络") { model.testNodes([node], subscriptionID: subscription.id) }
                            .disabled(state == .running || state == .queued)
                        if state == .running || state == .queued { ProgressView().controlSize(.small) }
                    }
                    proxyResult(state)
                }
            }
        }
    }

    @ViewBuilder private func fieldError(_ field: ProfileEditorField) -> some View {
        if editor.errorField == field, let message = editor.errorText {
            Label(message, systemImage: "exclamationmark.circle").font(.caption).foregroundStyle(.red)
        }
    }

    private enum Method: CaseIterable {
        case manual, saved, node, json

        var title: LocalizedStringKey {
            switch self {
            case .manual: return "自定义"
            case .saved: return "已添加的代理"
            case .node: return "订阅节点"
            case .json: return "高级 JSON"
            }
        }
    }

    private var method: Method {
        switch editor.values.outboundKind {
        case .direct: return .manual
        case .proxy: return editor.values.proxySource == .saved ? .saved : .manual
        case .node: return .node
        case .custom: return .json
        }
    }

    private func select(_ selected: Method) {
        guard selected != method else { return }
        if method == .manual { lastManualKind = editor.values.outboundKind }
        switch selected {
        case .manual, .saved:
            editor.values.proxySource = selected == .saved ? .saved : .currentEnvironment
            editor.values.outboundKind = selected == .saved ? .proxy : (lastManualKind ?? .proxy)
        case .node: editor.values.outboundKind = .node
        case .json: editor.values.outboundKind = .custom
        }
    }

    private var methodTabs: some View {
        HStack(spacing: 2) {
            ForEach(Method.allCases, id: \.self) { item in
                Button { select(item) } label: {
                    Text(item.title).lineLimit(1).padding(.horizontal, 17).frame(height: 30)
                        .foregroundStyle(method == item ? Color.accentColor : .primary)
                        .background {
                            if method == item {
                                RoundedRectangle(cornerRadius: 5).fill(Color(nsColor: .controlBackgroundColor))
                                    .shadow(color: .black.opacity(0.07), radius: 2, y: 1)
                            }
                        }.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(method == item ? .isSelected : [])
            }
        }
        .padding(4)
        .background(.quaternary.opacity(0.65), in: RoundedRectangle(cornerRadius: 7))
    }

    private var customProxyFields: some View {
        Group {
            ProxyFormRow("代理类型") {
                Button { showTypePicker.toggle() } label: {
                    HStack {
                        Text(editor.values.outboundKind == .direct ? L10n.text("直连") : DisplayText.proxyKind(editor.values.proxyKind))
                        Spacer()
                        Image(systemName: "chevron.down").font(.caption).foregroundStyle(.secondary)
                    }.proxyInput().contentShape(Rectangle())
                }.buttonStyle(.plain)
                .accessibilityLabel("代理类型")
                .accessibilityValue(editor.values.outboundKind == .direct ? L10n.text("直连") : DisplayText.proxyKind(editor.values.proxyKind))
                .frame(maxWidth: 350)
                .popover(isPresented: $showTypePicker, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 2) {
                        typeChoice(L10n.text("直连"), kind: nil)
                        ForEach(ProxyKind.allCases, id: \.self) { kind in
                            typeChoice(DisplayText.proxyKind(kind), kind: kind)
                        }
                    }.padding(6).frame(width: 200)
                }
            }
            ProxyFormRow("IP 查询渠道") {
                Button { showServicePicker.toggle() } label: {
                    HStack {
                        Text(verbatim: editor.values.ipLookupService.rawValue)
                        Spacer()
                        Image(systemName: "info.circle").foregroundStyle(.secondary)
                        Image(systemName: "chevron.down").font(.caption).foregroundStyle(.secondary)
                    }.proxyInput().contentShape(Rectangle())
                }
                .buttonStyle(.plain).frame(maxWidth: 350)
                .popover(isPresented: $showServicePicker, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(IPLookupService.allCases, id: \.self) { service in
                            dropdownOption(service.rawValue, selected: service == editor.values.ipLookupService) {
                                editor.values.ipLookupService = service
                                showServicePicker = false
                            }
                        }
                    }.padding(6).frame(width: 350)
                }
                .accessibilityLabel("IP 查询渠道").accessibilityValue(Text(verbatim: editor.values.ipLookupService.rawValue))
                .help("检查代理时通过此渠道查询出口 IP。")
            }
            if editor.values.outboundKind == .direct {
                ProxyFormRow("本机网络") {
                    Toggle("强制使用本机网络", isOn: $editor.values.bypassSystemProxy)
                }
            } else {
                if showLookupKey && editor.values.ipLookupService == .ipAPI {
                    ProxyFormRow("ip-api Pro 密钥") {
                        TextField("ip-api Pro 密钥", text: $lookupKey, prompt: Text("输入密钥后再次检查代理"))
                            .privacySensitive().autocorrectionDisabled()
                            .textFieldStyle(.plain).proxyInput().frame(maxWidth: 350)
                    }
                }
                ProxyFormRow("主机：端口") {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) { endpointFields.frame(width: 350); endpointActions }
                        VStack(alignment: .leading, spacing: 8) { endpointFields; endpointActions }
                    }
                }
                fieldError(.host)
                fieldError(.port)
                ProxyFormRow("代理账号") {
                    TextField("代理账号", text: $editor.values.proxyUsername, prompt: Text("可选"))
                        .textFieldStyle(.plain).focused(focusedField, equals: .username)
                        .proxyInput().frame(maxWidth: 350)
                }.id(ProfileEditorField.username)
                fieldError(.username)
                ProxyFormRow("代理密码") {
                    let key = editor.values.proxyPasswordKey(original: original)
                    CredentialField(model: model, key: key, replacement: $editor.values.proxyPassword, prompt: "可选")
                        .id(key).id(model.proxyCredentialRevision).accessibilityLabel("代理密码")
                        .textFieldStyle(.plain).focused(focusedField, equals: .password)
                        .proxyInput().frame(maxWidth: 350)
                }.id(ProfileEditorField.password)
                fieldError(.password)
                proxyResult(proxyTestState)
            }
        }
        .onChange(of: editor.values.proxyKind) { clearPrivateProxyTest() }
        .onChange(of: editor.values.ipLookupService) {
            clearPrivateProxyTest()
            showLookupKey = false
            lookupKey = ""
        }
        .onChange(of: lookupKey) { clearPrivateProxyTest() }
        .onChange(of: editor.values.outboundKind) { clearPrivateProxyTest() }
        .onChange(of: [editor.values.proxyHost, editor.values.proxyPort,
                       editor.values.proxyUsername, editor.values.proxyPassword]) { clearPrivateProxyTest() }
        .onDisappear { clearPrivateProxyTest() }
    }

    private func typeChoice(_ title: String, kind: ProxyKind?) -> some View {
        let selected = editor.values.outboundKind == .direct ? nil : editor.values.proxyKind
        return dropdownOption(title, selected: selected == kind) {
            if let kind { editor.values.proxyKind = kind }
            editor.values.proxySource = .currentEnvironment
            editor.values.outboundKind = kind == nil ? .direct : .proxy
            showTypePicker = false
        }
    }

    private func dropdownOption(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title)
                Spacer()
                if selected { Image(systemName: "checkmark").foregroundStyle(Color.accentColor) }
            }.padding(7).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var endpointFields: some View {
        HStack(spacing: 6) {
            TextField("服务器", text: $editor.values.proxyHost, prompt: Text("主机名或 IP，也可粘贴完整代理连接"))
                .focused(focusedField, equals: .host).id(ProfileEditorField.host)
                .onChange(of: editor.values.proxyHost) { old, new in
                    if let parsed = ProxyStringParser.parseForAutoFill(oldValue: old, newValue: new) {
                        editor.values.applyProxyConnection(parsed)
                    }
                }
            Text(verbatim: ":").foregroundStyle(.secondary)
            TextField("端口", text: $editor.values.proxyPort)
                .frame(width: 54).focused(focusedField, equals: .port).id(ProfileEditorField.port)
        }.textFieldStyle(.plain).autocorrectionDisabled().proxyInput()
    }

    private var endpointActions: some View {
        HStack(spacing: 10) {
            Button("检查代理") { testPrivateProxy() }
                .disabled(proxyTestTask != nil || editor.values.proxyHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button {
                guard let address = editor.values.proxyAddress else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(address, forType: .string)
            } label: { Image(systemName: "doc.on.doc") }
            .buttonStyle(.borderless).help("复制主机和端口").accessibilityLabel("复制主机和端口")
            .disabled(editor.values.proxyAddress == nil)
            if proxyTestTask != nil { ProgressView().controlSize(.small) }
        }.fixedSize()
    }

    @ViewBuilder private func proxyResult(_ state: ManagerModel.ProxyTestState?) -> some View {
        switch state {
        case .success(let result):
            Label("HTTPS 连接成功", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            LabeledContent("出口 IP", value: result.exitIP)
            LabeledContent("请求耗时", value: L10n.text("%lld ms", Int(result.duration * 1000)))
        case .failure(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
        default: EmptyView()
        }
    }

    @ViewBuilder private var savedProxyPicker: some View {
        ProxyFormRow("代理") {
            ProfileChoicePicker(title: L10n.text("选择代理"), choices: model.proxies.map {
                ProfileChoice(id: $0.id, title: $0.name, detail: "\(DisplayText.proxyKind($0.kind))  \($0.host):\($0.port)")
            }, selection: editor.values.proxyID, placeholder: editor.values.proxyID.map {
                L10n.text("已被删除的代理（%@）", String($0.uuidString.prefix(8)))
            }, clearSelection: { editor.values.proxyID = nil }) { editor.values.proxyID = $0 }
        }.id(ProfileEditorField.proxy)
        fieldError(.proxy)
        if model.proxies.isEmpty {
            Text("还没有已保存的代理。可切换到「当前环境」直接填写代理连接。")
                .foregroundStyle(.secondary)
        }
        if let proxy = editor.values.proxyID.flatMap(model.proxy) {
            if let username = proxy.username {
                ProxyFormRow("代理账号") { Text(verbatim: username).textSelection(.enabled) }
                ProxyFormRow("代理密码") { CredentialField(model: model, key: proxy.credentialKey).id(proxy.id).id(model.proxyCredentialRevision) }
            }
            if proxy.upstream != nil {
                LabeledContent("连接路径", value: model.connectionPath(proxy))
            }
            Button("作为当前环境的代理编辑") {
                editor.values.copyProxyParameters(from: proxy)
            }.disabled(proxy.upstream != nil)
            if proxy.upstream != nil {
                Text("此前置链路随已保存代理使用。").font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                if model.proxyTests[proxy.id] == .running {
                    ProgressView().controlSize(.small)
                    Button("取消测试") { model.cancelProxyTest(proxy.id) }
                } else {
                    Button("检查网络") { model.testProxy(proxy) }
                }
            }
            proxyResult(model.proxyTests[proxy.id])
        }
    }

    private var selectedSubscription: Subscription? {
        editor.values.subscriptionID.flatMap(model.subscription)
    }

    private var selectedNode: SubscriptionNode? {
        guard let nodeName = editor.values.nodeName else { return nil }
        return selectedSubscription?.nodes.first { $0.name == nodeName }
    }

    private var outboundFooter: String {
        switch editor.values.outboundKind {
        case .direct:
            return editor.values.bypassSystemProxy
                ? L10n.text("如果当前连不上本地网络，窗口会直接停止加载，不会偷偷切回代理软件。切换 Wi-Fi 或网线后，重启本环境即可生效。")
                : L10n.text("不设置应用内代理；如果电脑开着代理软件或 VPN，这个窗口会跟着电脑一起走。")
        case .custom: return L10n.text("保存前使用 sing-box 校验，校验成功不代表节点可达。配置随环境保存，修改在下次启动时生效；本地入站和默认路由由应用管理。")
        case .proxy: return L10n.text("可直接为当前环境填写 HTTP CONNECT 或 SOCKS5 代理，也可以选择已保存的代理。修改后需重启环境。")
        case .node: return L10n.text("启动时为这个环境单独起一个 sing-box，把节点转成本地 SOCKS5 交给 WebKit；节点连不上时页面加载失败，不会退回直连。节点按名字匹配，订阅刷新后仍然有效。")
        }
    }

    private func clearJSONCheck() {
        jsonCheckTask?.cancel()
        jsonCheckTask = nil
        jsonCheckResult = nil
    }

    private func checkCustomJSON() {
        let json = editor.values.customJSON
        jsonCheckResult = nil
        jsonCheckTask = Task {
            let result = await Task.detached {
                Result { _ = try CustomOutbound.checked(json) }
            }.value
            guard !Task.isCancelled else { return }
            jsonCheckResult = result
            jsonCheckTask = nil
        }
    }

    private func clearPrivateProxyTest() {
        proxyTestTask?.cancel()
        proxyTestTask = nil
        proxyTestState = nil
    }

    private func testPrivateProxy() {
        let values = editor.values
        let apiKey = lookupKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if values.ipLookupService == .ipAPI && apiKey.isEmpty {
            showLookupKey = true
            proxyTestState = .failure(DisplayText.describe(ProxyConnectionError.missingIPAPIKey))
            return
        }
        let profileID = original?.id
        proxyTestState = .running
        proxyTestTask = Task { @MainActor in
            let outcome: ManagerModel.ProxyTestState
            do {
                let proxy = try values.privateProxy()
                let password = try model.profileProxyPassword(for: values)
                outcome = .success(try await model.testPrivateProxy(proxy, password: password, profileID: profileID,
                                                                    service: values.ipLookupService, apiKey: apiKey))
            } catch {
                outcome = .failure(DisplayText.describe(error))
            }
            guard !Task.isCancelled else { return }
            proxyTestState = outcome
            proxyTestTask = nil
        }
    }

}

struct ProxyFormRow<Content: View>: View {
    let title: LocalizedStringKey
    @ViewBuilder let content: Content

    init(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        HStack(alignment: .center, spacing: 24) {
            Text(title).frame(width: 100, alignment: .trailing)
            content.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct ProfileNumberBadge: View {
    let number: Int
    var body: some View {
        Text(verbatim: String(number)).monospacedDigit().foregroundStyle(Color.accentColor)
            .padding(.horizontal, 9).frame(height: 28)
            .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 4))
            .textSelection(.enabled)
    }
}

private extension View {
    func proxyInput() -> some View {
        padding(.horizontal, 12).frame(maxWidth: .infinity, minHeight: 40)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color(nsColor: .separatorColor)))
    }
}
