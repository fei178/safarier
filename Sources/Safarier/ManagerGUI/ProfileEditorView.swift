import SwiftUI
import SafarierCore
import SafarierNetwork

/// 新建 / 编辑环境并选择出站；模式创建后不能改（数据目录跟着 id 走）。
struct ProfileEditorView: View {
    enum OutboundKind: Hashable {
        case direct
        case proxy
        case node
        case custom
    }

    /// 语言 / 时区从哪来。
    enum RegionSource: Hashable {
        /// 启动时按代理出口 IP 的国家自动匹配。
        case proxy
        case system
        case custom
    }

    @ObservedObject var model: ManagerModel
    @ObservedObject var editor: ProfileEditorState
    @State private var activeSection = ProfileEditorSection.basics
    @State private var showSummary = false
    @FocusState private var focusedField: ProfileEditorField?
    @State private var touchedName = false
    private var original: Profile? { editor.original }

    private static let languagePresets: [(title: String, value: String)] = [
        ("英语（美国）", "en-US, en"),
        ("英语（英国）", "en-GB, en"),
        ("日语", "ja-JP, ja"),
        ("韩语", "ko-KR, ko"),
        ("泰语", "th-TH, th"),
        ("简体中文", "zh-CN, zh"),
        ("繁体中文（台湾）", "zh-TW, zh"),
        ("繁体中文（香港）", "zh-HK, zh"),
        ("德语", "de-DE, de"),
        ("法语", "fr-FR, fr"),
        ("西班牙语", "es-ES, es"),
    ]

    var body: some View {
        ScrollViewReader { reader in
            GeometryReader { geometry in
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        Text(original == nil ? L10n.text("新建环境") : L10n.text("编辑环境"))
                            .font(.title2.bold())
                        if let original {
                            Text(original.name).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        if original == nil {
                            Button("批量创建环境") { model.selection = .bulkProfiles }
                                .buttonStyle(.borderless)
                        }
                        if geometry.size.width < 820 {
                            Button { showSummary.toggle() } label: { Label("配置概要", systemImage: "sidebar.right") }
                                .popover(isPresented: $showSummary) { summary(reader).frame(width: 240).padding() }
                        }
                    }
                    .padding(.horizontal, 20).padding(.top, 16)
                    HStack(spacing: 14) {
                        ForEach(ProfileEditorSection.allCases, id: \.self) { section in
                            Button {
                                activeSection = section
                                reader.scrollTo(section, anchor: .top)
                            } label: {
                                Text(section.title).fontWeight(activeSection == section ? .semibold : .regular)
                                    .foregroundStyle(activeSection == section ? Color.accentColor : .secondary)
                                    .padding(.vertical, 10)
                                    .overlay(alignment: .bottom) {
                                        if activeSection == section { Rectangle().fill(Color.accentColor).frame(height: 2) }
                                    }
                            }.buttonStyle(.plain)
                        }
                    }.padding(.horizontal, 20)
                    Divider()
                    HStack(alignment: .top, spacing: 0) {
                        form
                        if geometry.size.width >= 820 {
                            Divider()
                            ScrollView { summary(reader).padding(16) }.frame(width: 210)
                        }
                    }
                    Divider()
                    footer
                }
                .onAppear {
                    if let quickField = model.profileEditorFocus {
                        model.profileEditorFocus = nil
                        focus(quickField, reader: reader)
                    }
                }
                .onChange(of: editor.errorText) {
                    if editor.errorText != nil, let field = editor.errorField {
                        focus(field, reader: reader)
                    }
                }
            }
        }
        .disabled(editor.isSaving)
        .onChange(of: focusedField) { previous, _ in
            if previous == .name { touchedName = true }
        }
        .onChange(of: editor.values) {
            if editor.errorField != nil { editor.errorText = nil }
        }
        .onChange(of: editor.values.outboundKind) {
            editor.errorText = nil
            if editor.values.outboundKind != .direct {
                editor.values.bypassSystemProxy = false
            }
            let follow = editor.values.outboundKind != .direct
            // 未手动改过 WebRTC 开关时：新环境或原本直连的环境切到代理/节点/自定义出站自动开启「关闭 WebRTC」，新环境切回直连则恢复默认。
            if !editor.userToggledWebRTC, original == nil || original?.hasOutboundProxy == false {
                if follow {
                    editor.values.spi.insert(.disableWebRTC)
                } else if original == nil {
                    editor.values.spi.remove(.disableWebRTC)
                }
            }
            // 新环境：选了代理或节点就默认跟随代理出口，改回直连就回到跟随系统（自定义的不动）。
            guard original == nil else { return }
            if follow ? editor.values.languageSource == .system : editor.values.languageSource == .proxy { editor.values.languageSource = follow ? .proxy : .system }
            if follow ? editor.values.timeZoneSource == .system : editor.values.timeZoneSource == .proxy { editor.values.timeZoneSource = follow ? .proxy : .system }
        }
        .onChange(of: editor.values.mode) {
            if original == nil { editor.values.spi = Self.defaultSPI(for: editor.values.mode, hasProxy: editor.values.outboundKind != .direct) }
        }
    }

    private var form: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    formSections
                }
                .padding(16)
            }
            .coordinateSpace(name: "profileForm")
            .trackEditorSection(height: geometry.size.height, active: $activeSection)
        }
    }

    @ViewBuilder private var formSections: some View {
        ProfileFormSection {
            ProfileFormRow("环境编号") {
                if let original, let number = model.profileNumbers[original.id] {
                    Text(verbatim: String(number)).monospacedDigit()
                } else {
                    Text(L10n.text("预计 %lld，创建时自动分配", model.profileNumbers.next)).foregroundStyle(.secondary)
                }
            }
            ProfileFormRow("名称（必填）") {
                HStack {
                    TextField("名称", text: $editor.values.name, prompt: Text("例如：美国-工作"))
                        .labelsHidden().focused($focusedField, equals: .name)
                    Text(verbatim: "\(editor.values.name.trimmingCharacters(in: .whitespacesAndNewlines).count)/\(Profile.maxNameLength)")
                        .monospacedDigit().font(.caption).foregroundStyle(.secondary)
                }
            }
            .id(ProfileEditorField.name)
            nameFeedback
            ProfileFormRow("沙盒模式") {
                Picker("沙盒模式", selection: $editor.values.mode) {
                    Text("持久").tag(ProfileMode.persistent)
                    Text("临时").tag(ProfileMode.ephemeral)
                }.labelsHidden().pickerStyle(.segmented).disabled(original != nil)
            }.id(ProfileEditorField.mode)
            ProfileFormRow("分组") {
                ProfileOrganizationFields(catalog: model.organization, values: $editor.values)
            }
            ProfileFormRow("备注") {
                TextField("备注", text: $editor.values.notes, prompt: Text("可选"), axis: .vertical)
                    .labelsHidden().lineLimit(4...10).autocorrectionDisabled().focused($focusedField, equals: .notes)
            }.id(ProfileEditorField.notes)
        } header: { Text("基础设置") } footer: {
            Text(DisplayText.modeDetail(editor.values.mode) + (original == nil ? L10n.text("。") : L10n.text("。模式创建后不能更改。")))
        }
        .editorSection(.basics)
        ProfileCookieDraftSection(editor: editor, model: model)
        if let original {
            ProfileMetadataSections(model: model, profile: original)
        }
        ProfileProxySection(model: model, editor: editor, focusedField: $focusedField)
            .editorSection(.network)
        ProfileAccountSection(model: model, accounts: $editor.values.accounts)
            .id(ProfileEditorField.accounts).editorSection(.accounts)

        ProfileFormSection {
            ProfileFormRow("语言") {
                regionSourcePicker(L10n.text("语言"), selection: $editor.values.languageSource, isLanguage: true)
                    .pickerStyle(.segmented).labelsHidden()
            }.id(ProfileEditorField.languageSource)
            fieldError(.languageSource)
            if editor.values.languageSource == .custom {
                ProfileFormRow("语言标签") {
                    HStack(spacing: 6) {
                        TextField("语言标签", text: $editor.values.languages, prompt: Text("例如 en-US, en"))
                            .labelsHidden()
                            .autocorrectionDisabled()
                            .focused($focusedField, equals: .languages)
                        Menu {
                            ForEach(Self.languagePresets, id: \.value) { preset in
                                Button(L10n.text(preset.title) + "  " + preset.value) { editor.values.languages = preset.value }
                            }
                        } label: {
                            Image(systemName: "character.bubble")
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .help("常用语言")
                    }
                }.id(ProfileEditorField.languages)
                fieldError(.languages)
            }
            ProfileFormRow("时区") {
                regionSourcePicker(L10n.text("时区"), selection: $editor.values.timeZoneSource)
                    .pickerStyle(.segmented).labelsHidden()
            }.id(ProfileEditorField.timeZoneSource)
            fieldError(.timeZoneSource)
            if editor.values.timeZoneSource == .custom {
                ProfileFormRow("时区标识") {
                    HStack(spacing: 6) {
                        TextField("时区标识", text: $editor.values.timeZone, prompt: Text("例如 America/Los_Angeles"))
                            .labelsHidden()
                            .autocorrectionDisabled()
                            .focused($focusedField, equals: .timeZone)
                        TimeZoneMenu(selection: $editor.values.timeZone)
                    }
                }.id(ProfileEditorField.timeZone)
                fieldError(.timeZone)
            }
        } header: {
            Text("区域与语言")
        } footer: {
            ProfileFormHelp(text: regionFooter)
        }
        .editorSection(.region)

        ProfileFormSection {
            Picker("模拟机型", selection: $editor.values.deviceModel) {
                Text("跟随系统").tag(String?.none)
                ForEach(MacDeviceModel.categories, id: \.self) { category in
                    Section(L10n.text(category)) {
                        ForEach(MacDeviceModel.presets.filter { $0.category == category }) { preset in
                            Text(preset.name).tag(String?.some(preset.id))
                        }
                    }
                }
            }
            .id(ProfileEditorField.device)
            fieldError(.device)
            if let preset = editor.values.deviceModel.flatMap(MacDeviceModel.preset) {
                let initial = BrowserSession.ViewportFit.estimated(for: preset).actual
                LabeledContent("芯片参考规格", value: DisplayText.hardware(preset))
                LabeledContent("显示器", value: DisplayText.display(preset))
                LabeledContent("目标屏幕", value: DisplayText.screen(preset))
                LabeledContent("推荐视口", value: DisplayText.viewport(preset.viewportSize))
                LabeledContent("预计初始视口", value: DisplayText.viewport(initial))
            }
        } header: { Text("机型模拟") } footer: { EmptyView() }
        .editorSection(.device)

        ProfileFormSection {
            ForEach(SPIFeatures.tokens, id: \.name) { token in
                let text = DisplayText.spi(token.feature)
                Toggle(text.title, isOn: binding(for: token.feature))
                    .help(text.detail).accessibilityHint(text.detail)
            }
            Toggle(isOn: $editor.values.hideApplePayCardStatus) {
                Text("隐藏 Apple Pay 银行卡状态")
                Text("仅在起源浏览器接口开启时生效。关闭银行卡状态查询以改善检测兼容性；不提供 Apple Pay 支付权限。修改后重启环境生效。")
            }
            .disabled(!editor.values.spi.contains(.safariAPIs))
        } header: {
            Text("隐私与指纹保护")
        } footer: {
            Text("基于系统 WebKit 原生能力实现，不向网页注入任何篡改脚本。高级隐私保护、起源浏览器接口与字体、按语言收窄字体已默认开启；配置代理或节点时默认一并关闭 WebRTC，防止 STUN 泄露真实 IP。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .id("profilePrivacy")

        StartupTabsSection(tabs: $editor.values.startupTabs, showsAllValidationErrors: startupErrorID != nil,
                           validationFocusID: startupErrorID)
            .id(ProfileEditorField.startupTabs)
            .editorSection(.tabs)
    }

    private var startupErrorID: UUID? {
        guard editor.errorText != nil, case .startupTab(let id) = editor.errorField else { return nil }
        return id
    }

    @ViewBuilder private var nameFeedback: some View {
        let name = editor.values.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.count > Profile.maxNameLength {
            inlineError(DisplayText.describe(ProfileValidationError.nameTooLong(name.count)))
        } else if touchedName && name.isEmpty {
            inlineError(DisplayText.describe(ProfileValidationError.emptyName))
        } else {
            fieldError(.name)
        }
    }

    @ViewBuilder private func fieldError(_ field: ProfileEditorField) -> some View {
        if editor.errorField == field, let message = editor.errorText { inlineError(message) }
    }

    private func inlineError(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.circle")
            .font(.caption).foregroundStyle(.red).textSelection(.enabled)
    }

    private func focus(_ field: ProfileEditorField, reader: ScrollViewProxy) {
        activeSection = field.section
        reader.scrollTo(field, anchor: .center)
        switch field {
        case .name, .notes, .languages, .timeZone, .host, .port, .username, .password, .json:
            focusedField = field
        default: break
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Button(original == nil ? L10n.text("创建") : L10n.text("保存")) { save() }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(!editor.hasChanges)
            Button("取消", role: .cancel) {
                if let original { editor.reset(to: model.profile(original.id) ?? original) }
                else { model.finishNewProfile() }
                model.showProfileList()
            }.keyboardShortcut(.cancelAction)
            if let original, editor.hasChanges {
                Button("还原") { editor.reset(to: model.profile(original.id) ?? original) }
            }
            if editor.isSaving { ProgressView().controlSize(.small) }
            if let error = editor.errorText {
                Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                    .textSelection(.enabled)
            } else if let original, model.runState(original.id) != .stopped {
                Text("这个环境正在运行，修改在下次启动时生效").foregroundStyle(.secondary)
            } else if original != nil, editor.hasChanges {
                Text("未保存的修改").foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }.font(.callout).padding(14)
    }

    private func summary(_ reader: ScrollViewProxy) -> some View {
        let values = editor.values
        return VStack(alignment: .leading, spacing: 12) {
            Text("配置概要").font(.headline)
            Divider()
            summaryRow("沙盒模式", DisplayText.mode(values.mode), field: .mode, reader: reader)
            summaryRow("出站", outboundSummary, field: outboundField, reader: reader)
            summaryRow("语言", regionSummary(values.languageSource, custom: values.languages, language: true),
                       field: values.languageSource == .custom ? .languages : .languageSource, reader: reader)
            summaryRow("时区", regionSummary(values.timeZoneSource, custom: values.timeZone, language: false),
                       field: values.timeZoneSource == .custom ? .timeZone : .timeZoneSource, reader: reader)
            summaryRow("机型", values.deviceModel.flatMap(MacDeviceModel.preset)?.name ?? L10n.text("跟随系统"), field: .device, reader: reader)
            summaryRow("启动页签", String(values.startupTabs.filter(\.isEnabled).count), field: .startupTabs, reader: reader)
            Divider()
            Button {
                showSummary = false
                reader.scrollTo("profilePrivacy", anchor: .top)
            } label: {
                VStack(alignment: .leading, spacing: 8) {
                    Text("隐私与指纹保护").fontWeight(.medium)
                    ForEach(SPIFeatures.tokens.filter { values.spi.contains($0.feature) }, id: \.name) { token in
                        Label(DisplayText.spi(token.feature).title, systemImage: "checkmark")
                    }
                }
            }.buttonStyle(.plain)
        }.font(.callout).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func summaryRow(_ title: LocalizedStringKey, _ value: String, field: ProfileEditorField,
                            reader: ScrollViewProxy) -> some View {
        Button {
            if showSummary {
                // 先收起窄窗口的浮层，再把键盘焦点还给表单。
                showSummary = false
                Task { @MainActor in
                    await Task.yield()
                    focus(field, reader: reader)
                }
            } else {
                focus(field, reader: reader)
            }
        } label: {
            LabeledContent(title, value: value)
                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private var outboundField: ProfileEditorField {
        switch editor.values.outboundKind {
        case .direct: return .outbound
        case .custom: return .json
        case .proxy: return editor.values.proxySource == .saved ? .proxy : .host
        case .node: return editor.values.subscriptionID.flatMap(model.subscription) == nil ? .subscription : .node
        }
    }

    private var outboundSummary: String {
        let values = editor.values
        switch values.outboundKind {
        case .direct: return values.bypassSystemProxy ? L10n.text("本机网络") : L10n.text("直连")
        case .proxy:
            if values.proxySource == .saved { return values.proxyID.flatMap(model.proxy)?.name ?? L10n.text("已保存代理") }
            return DisplayText.proxyKind(values.proxyKind)
        case .node: return values.nodeName ?? L10n.text("订阅节点")
        case .custom: return L10n.text("高级 JSON")
        }
    }

    private func regionSummary(_ source: RegionSource, custom: String, language: Bool) -> String {
        switch source {
        case .custom: return custom.isEmpty ? L10n.text("自定义") : custom
        case .proxy: return L10n.text("跟随代理")
        case .system: return language ? L10n.text("跟随时区") : L10n.text("跟随系统")
        }
    }

    private var regionFooter: String {
        guard editor.values.languageSource == .proxy || editor.values.timeZoneSource == .proxy else {
            return L10n.text("自动语言按配置的时区匹配；未设置地区时区时跟随系统。自定义语言优先，字体按生效语言过滤。修改后需重启环境。")
        }
        return L10n.text("跟随代理：每次启动经代理查询出口地区和时区，时区跟随时一并开启引擎层同步。自动语言优先匹配生效时区；查询失败时按节点名称推断，仍无法判断则跟随系统。自定义语言优先。")
    }

    /// 选了「自定义」却没填：报错，不悄悄存成「跟随系统」。
    static func customRegionError(languageSource: RegionSource, languages: String, timeZoneSource: RegionSource, timeZone: String) -> String? {
        customRegionIssue(languageSource: languageSource, languages: languages, timeZoneSource: timeZoneSource, timeZone: timeZone)?.message
    }

    static func customRegionIssue(languageSource: RegionSource, languages: String, timeZoneSource: RegionSource,
                                  timeZone: String) -> (field: ProfileEditorField, message: String)? {
        if languageSource == .custom, !languages.split(separator: ",").contains(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) {
            return (.languages, L10n.text("请填写语言标签（例如 en-US, en），或改选「跟随时区」。"))
        }
        if timeZoneSource == .custom, timeZone.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return (.timeZone, L10n.text("请填写时区（例如 America/Los_Angeles），或改选「跟随系统」。"))
        }
        return nil
    }

    private func regionSourcePicker(_ title: String, selection: Binding<RegionSource>, isLanguage: Bool = false) -> some View {
        Picker(title, selection: selection) {
            Text(DisplayText.followProxy).tag(RegionSource.proxy)
            if isLanguage {
                Text("跟随时区").tag(RegionSource.system)
            } else {
                Text("跟随系统").tag(RegionSource.system)
            }
            Text("自定义").tag(RegionSource.custom)
        }
    }

    /// 新环境默认开启全部原生隐私保护（直连时 WebRTC 和 WebGPU 除外，配置代理时一并开启关闭 WebRTC），持久和临时环境一样。
    static func defaultSPI(for mode: ProfileMode, hasProxy: Bool = false) -> SPIFeatures {
        SPIFeatures.defaultFeatures(hasProxy: hasProxy)
    }

    private func binding(for feature: SPIFeatures) -> Binding<Bool> {
        Binding(
            get: { editor.values.spi.contains(feature) },
            set: { enabled in
                if feature == .disableWebRTC { editor.userToggledWebRTC = true }
                if enabled { editor.values.spi.insert(feature) } else { editor.values.spi.remove(feature) }
            }
        )
    }

    private func save() {
        Task { @MainActor in
            let page = model.selection
            let isNew = original == nil
            guard await editor.save(using: model, selectSavedProfile: false), let saved = editor.original else { return }
            if isNew { model.finishNewProfile() }
            if model.selection == page { model.showProfileList(focusing: saved.id, newlyCreated: isNew) }
        }
    }

}

/// 常用时区 + 按地区分组的完整列表。
struct TimeZoneMenu: View {
    @Binding var selection: String

    private static let common = [
        "America/Los_Angeles", "America/Denver", "America/Chicago", "America/New_York",
        "Europe/London", "Europe/Paris", "Europe/Berlin",
        "Asia/Tokyo", "Asia/Seoul", "Asia/Bangkok", "Asia/Singapore", "Asia/Hong_Kong", "Asia/Taipei", "Asia/Shanghai",
        "Australia/Sydney",
    ]

    private static let choices: [ProfileChoice<String>] = {
        let identifiers = common + TimeZone.knownTimeZoneIdentifiers.filter { !common.contains($0) }.sorted()
        return identifiers.map {
            ProfileChoice(id: $0, title: $0, detail: DisplayText.shortTimeZone($0))
        }
    }()

    var body: some View {
        ProfileChoicePicker(title: L10n.text("选择时区"), choices: Self.choices, selection: selection, showsSelection: false) { selection = $0 }
        .fixedSize()
        .help("选择时区")
    }
}

/// 订阅节点选择：按名称或服务器搜索。
struct NodePickerView: View {
    @ObservedObject var model: ManagerModel
    let subscriptionID: UUID?
    let nodes: [SubscriptionNode]
    let selection: String?
    let onSelect: (String) -> Void

    @State private var query = ""
    @State private var latencyOrder = SortOrder.forward

    private var rows: [SubscriptionNodeTableRow] {
        SubscriptionNodeTableRow.makeRows(nodes, query: query) { node in
            subscriptionID.flatMap { model.nodeTestState(subscriptionID: $0, node: node) }
        }.sorted(using: SubscriptionLatencyComparator(order: latencyOrder))
    }

    var body: some View {
        let rows = rows
        VStack(spacing: 0) {
            TextField("搜索名称或服务器", text: $query)
                .autocorrectionDisabled()
                .textFieldStyle(.roundedBorder)
                .padding(10)
            Divider()
            if let subscriptionID {
                HStack {
                    Button {
                        latencyOrder = latencyOrder == .forward ? .reverse : .forward
                    } label: {
                        Label("HTTPS 延迟", systemImage: latencyOrder == .forward ? "arrow.up" : "arrow.down")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .help("切换延迟升序或降序，失败节点始终置底。")
                    .accessibilityValue(latencyOrder == .forward ? L10n.text("延迟从低到高") : L10n.text("延迟从高到低"))
                    Spacer()
                    if model.isTestingNodes(subscriptionID: subscriptionID) {
                        Button("取消测试") { model.cancelNodeTests(subscriptionID: subscriptionID) }
                    } else {
                        Button("测试当前列表") { model.testNodes(rows.map(\.node), subscriptionID: subscriptionID) }
                            .disabled(rows.isEmpty)
                    }
                }.padding(.horizontal, 10).padding(.vertical, 6)
            }
            List(rows) { row in
                let node = row.node
                HStack(spacing: 8) {
                    Button { onSelect(node.name) } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark")
                                .font(.caption.weight(.bold))
                                .opacity(node.name == selection ? 1 : 0)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(node.name).lineLimit(1)
                                Text(verbatim: "\(node.server):\(node.serverPort)")
                                    .font(.caption)
                                    .monospaced()
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 8)
                            ProtocolBadge(type: node.type)
                            if subscriptionID != nil {
                                ProxyLatencyView(state: row.testState)
                                    .font(.caption)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if let subscriptionID {
                        Button { model.testNodes([node], subscriptionID: subscriptionID) } label: {
                            Image(systemName: "speedometer")
                        }
                        .buttonStyle(.borderless)
                        .help("测试延迟")
                        .disabled(row.testState == .running || row.testState == .queued)
                    }
                }
            }
            .listStyle(.plain)
            Divider()
            Text(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                 ? L10n.text("共 %lld 个节点", nodes.count) : L10n.text("%lld / %lld 个节点", rows.count, nodes.count))
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(6)
        }
        .frame(width: 520, height: 480)
    }
}
