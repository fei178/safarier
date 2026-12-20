import SwiftUI
import SafarierCore
import SafarierNetwork

enum ProfileProxySource: Hashable {
    case currentEnvironment
    case saved
}

/// 新建与详情页共用的表单值；未完成或无效的输入只留在内存中。
struct ProfileEditorValues: Equatable {
    private let profileID: UUID
    private let proxyPasswordRevision: UUID?
    var name: String
    var accounts: [ProfileAccountDraft] {
        didSet {
            // 只联动平台自动提供的页签，不改用户自填、暂停或删除的页签。
            let previous = Profile.defaultTabs(for: oldValue.map(\.account), unassignedID: profileID)
            let next = Profile.defaultTabs(for: accounts.map(\.account), unassignedID: profileID)
            if previous != next, startupTabs == previous.map(StartupTabDraft.init) {
                startupTabs = next.map(StartupTabDraft.init)
            }
        }
    }
    var accountSecrets: [UUID: String] {
        accounts.reduce(into: [:]) { $1.addSecrets(to: &$0) }
    }
    var groupID: UUID?
    var tagIDs: [UUID]
    var newOptions = ProfileOrganization()
    var selectedNewOptions: ProfileOrganization {
        ProfileOrganization(groups: newOptions.groups.filter { $0.id == groupID },
                            tags: newOptions.tags.filter { tagIDs.contains($0.id) })
    }
    var mode: ProfileMode
    var languageSource: ProfileEditorView.RegionSource
    var languages: String
    var timeZoneSource: ProfileEditorView.RegionSource
    var timeZone: String
    var startupTabs: [StartupTabDraft]
    var outboundKind: ProfileEditorView.OutboundKind
    var proxySource: ProfileProxySource
    var proxyID: UUID?
    var copiedProxy: ProxySettings?
    var proxyKind: ProxyKind
    var ipLookupService: IPLookupService
    var proxyHost: String
    var proxyPort: String
    var proxyUsername: String
    var proxyPassword: String
    var cookieText: String
    var cookieDomain: String
    var subscriptionID: UUID?
    var nodeName: String?
    var deviceModel: String?
    var spi: SPIFeatures
    var hideApplePayCardStatus: Bool
    var notes: String
    var customJSON: String
    var bypassSystemProxy: Bool

    init(original: Profile?) {
        profileID = original?.id ?? UUID()
        proxyPasswordRevision = original?.privateProxy?.passwordRevision
        name = original?.name ?? ""
        accounts = (original?.accounts ?? []).map { ProfileAccountDraft(account: $0) }
        groupID = original?.groupID
        tagIDs = original?.tagIDs ?? []
        mode = original?.mode ?? .persistent
        languageSource = original.map {
            $0.followProxyLanguages ? .proxy : $0.languages.isEmpty ? .system : .custom
        } ?? .proxy
        languages = original?.languages.joined(separator: ", ") ?? ""
        timeZoneSource = original.map {
            $0.followProxyTimeZone ? .proxy : $0.timeZoneIdentifier == nil ? .system : .custom
        } ?? .proxy
        timeZone = original?.timeZoneIdentifier ?? ""
        startupTabs = (original?.managerStartupTabs ?? Profile.defaultTabs(for: [], unassignedID: profileID)).map(StartupTabDraft.init)
        customJSON = original?.customOutboundJSON ?? CustomOutbound.defaultJSON
        switch original?.outbound {
        case .customSingbox:
            outboundKind = .custom
            bypassSystemProxy = false
        case .subscriptionNode:
            outboundKind = .node
            bypassSystemProxy = false
        case .proxy, .privateProxy:
            outboundKind = .proxy
            bypassSystemProxy = false
        case .direct(let bypass):
            outboundKind = .direct
            bypassSystemProxy = bypass
        case nil:
            outboundKind = .proxy
            bypassSystemProxy = false
        }
        proxyID = original?.proxyID
        proxySource = original?.privateProxy == nil && original?.proxyID != nil ? .saved : .currentEnvironment
        proxyKind = original?.privateProxy?.kind ?? .socks5
        ipLookupService = original?.ipLookupService ?? .ip2Location
        proxyHost = original?.privateProxy?.host ?? ""
        proxyPort = original?.privateProxy.map { String($0.port) } ?? "1080"
        proxyUsername = original?.privateProxy?.username ?? ""
        proxyPassword = ""
        cookieText = ""
        cookieDomain = ""
        subscriptionID = original?.subscriptionID
        nodeName = original?.nodeName
        deviceModel = original == nil ? MacDeviceModel.randomPreset().id : original?.deviceModel
        spi = original?.spi ?? ProfileEditorView.defaultSPI(for: .persistent, hasProxy: true)
        hideApplePayCardStatus = original?.hideApplePayCardStatus ?? true
        notes = original?.notes ?? ""
    }

    mutating func applyProxyConnection(_ parsed: ParsedProxyString) {
        proxyHost = parsed.host
        proxyPort = String(parsed.port)
        if let kind = parsed.kind { proxyKind = kind }
        proxyUsername = parsed.username ?? ""
        proxyPassword = parsed.password ?? ""
    }

    func privateProxy() throws -> ProfileProxy {
        guard let port = Int(proxyPort), (1...65535).contains(port) else {
            throw ProxyManagementError.invalidPort
        }
        let username = proxyUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        if !proxyPassword.isEmpty, username.isEmpty { throw ProxyManagementError.emptyUsername }
        var proxy = ProfileProxy(kind: proxyKind, host: proxyHost.trimmingCharacters(in: .whitespacesAndNewlines),
                                 port: port, username: username.isEmpty ? nil : username)
        if copiedProxy == nil { proxy.passwordRevision = proxyPasswordRevision }
        return proxy
    }

    /// 预览与保存用相同的代理来源；改过主机、协议、端口或用户名就不再回显旧密码。
    func proxyPasswordKey(original: Profile?) -> String? {
        guard outboundKind == .proxy, proxySource == .currentEnvironment,
              let proxy = try? privateProxy(), proxy.username != nil else { return nil }
        if let copiedProxy, copiedProxy.privateProxy == proxy { return copiedProxy.credentialKey }
        guard let original, original.privateProxy == proxy else { return nil }
        return proxy.credentialKey(for: original.id)
    }

    var proxyAddress: String? {
        guard let port = Int(proxyPort) else { return nil }
        let settings = ProxySettings(name: "", kind: proxyKind,
                                     host: proxyHost.trimmingCharacters(in: .whitespacesAndNewlines), port: port)
        guard (try? settings.validate()) != nil else { return nil }
        return settings.address
    }

    mutating func copyProxyParameters(from proxy: ProxySettings) {
        guard proxy.upstream == nil else { return }
        copiedProxy = proxy
        proxyKind = proxy.kind
        proxyHost = proxy.host
        proxyPort = String(proxy.port)
        proxyUsername = proxy.username ?? ""
        proxyPassword = ""
        proxySource = .currentEnvironment
    }

    func outbound() throws -> Profile.Outbound {
        switch outboundKind {
        case .custom:
            return .customSingbox(customJSON)
        case .direct:
            return .direct(bypassSystemProxy: bypassSystemProxy)
        case .proxy:
            if proxySource == .currentEnvironment {
                return .privateProxy(try privateProxy())
            } else if let proxyID {
                return .proxy(proxyID)
            } else {
                throw ProfileEditorError.field(.proxy, L10n.text("请选择代理。"))
            }
        case .node:
            guard let subscriptionID, let nodeName else {
                throw ProfileEditorError.field(self.subscriptionID == nil ? .subscription : .node, L10n.text("请选择订阅和节点。"))
            }
            return .subscriptionNode(subscriptionID: subscriptionID, nodeName: nodeName)
        }
    }

    func applyAccountsAndTabs(to profile: inout Profile) throws {
        profile.accounts = try accounts.map { draft in
            try draft.validated(original: profile.accounts.first { $0.id == draft.id })
        }
        profile.managerStartupTabs = try startupTabs.enumerated().map { try $0.element.validatedTab(at: $0.offset) }
    }

    func profile(original: Profile?) throws -> Profile {
        if outboundKind == .direct, languageSource == .proxy || timeZoneSource == .proxy {
            throw ProfileEditorError.field(languageSource == .proxy ? .languageSource : .timeZoneSource, L10n.text("「跟随代理」需要选择独立代理或订阅节点。"))
        }
        if let issue = ProfileEditorView.customRegionIssue(languageSource: languageSource, languages: languages, timeZoneSource: timeZoneSource, timeZone: timeZone) {
            throw ProfileEditorError.field(issue.field, issue.message)
        }

        var profile = original ?? Profile(id: profileID, name: name, mode: mode)
        profile.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        profile.followProxyLanguages = languageSource == .proxy
        profile.languages = languageSource != .custom ? [] : languages.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        profile.followProxyTimeZone = timeZoneSource == .proxy
        let zone = timeZone.trimmingCharacters(in: .whitespacesAndNewlines)
        profile.timeZoneIdentifier = timeZoneSource != .custom || zone.isEmpty ? nil : zone
        try applyAccountsAndTabs(to: &profile)
        profile.setOutbound(try outbound())
        profile.groupID = groupID
        profile.tagIDs = tagIDs
        profile.ipLookupService = ipLookupService
        profile.deviceModel = deviceModel
        profile.spi = spi
        profile.hideApplePayCardStatus = hideApplePayCardStatus
        profile.notes = notes.trimmingCharacters(in: .whitespacesAndNewlines)

        try profile.validate()
        return profile
    }
}

enum ProfileEditorSection: CaseIterable {
    case basics, network, accounts, region, device, tabs

    var title: String {
        switch self {
        case .basics: return L10n.text("基础设置")
        case .accounts: return L10n.text("账号平台")
        case .network: return L10n.text("网络")
        case .region: return L10n.text("区域与语言")
        case .device: return L10n.text("机型与隐私")
        case .tabs: return L10n.text("启动页签")
        }
    }

}

enum ProfileEditorField: Hashable {
    case name, notes, mode, cookieText, cookieDomain, accounts
    case outbound, proxy, host, port, username, password, subscription, node, json
    case languages, timeZone, languageSource, timeZoneSource
    case device, startupTabs, startupTab(UUID)

    var section: ProfileEditorSection {
        switch self {
        case .name, .notes, .mode, .cookieText, .cookieDomain: return .basics
        case .outbound, .proxy, .host, .port, .username, .password, .subscription, .node, .json: return .network
        case .languages, .timeZone, .languageSource, .timeZoneSource: return .region
        case .accounts: return .accounts
        case .device: return .device
        case .startupTabs, .startupTab: return .tabs
        }
    }

    static func containing(_ error: Error, values: ProfileEditorValues) -> Self? {
        switch error {
        case is ProfileAccountError: return .accounts
        case ProfileEditorError.field(let field, _): return field
        case ProfileValidationError.emptyName, ProfileValidationError.nameTooLong: return .name
        case CookieImportError.missingDomain, CookieImportError.invalidDomain: return .cookieDomain
        case is CookieImportError: return .cookieText
        case is ProfileCookieError: return .cookieText
        case ProfileValidationError.invalidLanguageTag: return .languages
        case ProfileValidationError.unknownTimeZone: return .timeZone
        case ProfileValidationError.unknownDeviceModel: return .device
        case ProfileValidationError.invalidStartupTab(let position):
            return values.startupTabs.indices.contains(position - 1) ? .startupTab(values.startupTabs[position - 1].id) : nil
        case ProxyValidationError.emptyHost, ProxyValidationError.invalidHost: return .host
        case ProxyManagementError.invalidPort, ProxyValidationError.invalidPort: return .port
        case ProxyManagementError.emptyUsername: return .username
        case ProxyManagementError.missingPassword: return .password
        case is CustomOutboundError, is SingboxProcessError: return .json
        case ProfileValidationError.missingNodeName: return .node
        case ProfileValidationError.conflictingOutbound: return .outbound
        default: return nil
        }
    }
}

enum ProfileEditorError: LocalizedError {
    case field(ProfileEditorField, String)
    case changedExternally

    var errorDescription: String? {
        switch self {
        case .field(_, let message): return message
        case .changedExternally: return L10n.text("环境已在其他位置修改，请先还原为最新设置，再重新编辑。")
        }
    }
}

/// 管理器按环境保留草稿，新建页使用独立草稿。
@MainActor
final class ProfileEditorState: ObservableObject {
    @Published var values: ProfileEditorValues
    @Published private(set) var original: Profile?
    private(set) var errorField: ProfileEditorField?
    var errorSection: ProfileEditorSection? { errorField?.section }
    @Published var errorText: String?
    @Published private(set) var isSaving = false
    @Published var cookieDraft: ProfileCookieDraft?
    var userToggledWebRTC = false

    init(original: Profile?) {
        self.original = original
        values = ProfileEditorValues(original: original)
    }

    var hasChanges: Bool {
        guard let original else { return true }
        return cookieDraft?.changed.isEmpty == false || (try? values.profile(original: original)) != original
            || (values.outboundKind == .proxy && values.proxySource == .currentEnvironment
                && !values.proxyPassword.isEmpty)
            || !values.cookieText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func receive(_ profile: Profile) {
        guard !isSaving, !hasChanges, profile != original else { return }
        reset(to: profile)
    }

    func reset(to profile: Profile) {
        guard !isSaving else { return }
        accept(profile)
    }

    private func accept(_ profile: Profile) {
        original = profile
        cookieDraft = nil
        values = ProfileEditorValues(original: profile)
        userToggledWebRTC = false
        errorField = nil
        errorText = nil
    }

    @discardableResult
    func save(using model: ManagerModel, selectSavedProfile: Bool,
              executableURL: URL = SingboxProcessManager.defaultExecutableURL) async -> Bool {
        guard !isSaving else { return false }
        errorText = nil
        errorField = nil
        isSaving = true
        defer { isSaving = false }
        do {
            let profile = try values.profile(original: original)
            let rawCookies = values.cookieText.trimmingCharacters(in: .whitespacesAndNewlines)
            let cookieResult = !rawCookies.isEmpty
                ? try CookieImportParser.parse(rawCookies, defaultDomain: values.cookieDomain)
                : nil
            var draft = cookieDraft ?? ProfileCookieDraft()
            if let cookieResult { draft.merge(cookieResult.cookies) }
            let isNew = original == nil
            var pendingCookies: PendingCookieImport?
            if isNew {
                if cookieDraft == nil, cookieResult != nil {
                    pendingCookies = PendingCookieImport(raw: rawCookies, targetDomain: values.cookieDomain)
                } else {
                    pendingCookies = try ProfileCookieSnapshot(pending: draft.entries).encodedPending()
                }
            }
            func saveMetadata() async throws {
                try await model.saveValidated(profile, isNew: isNew, executableURL: executableURL,
                                              expectedProfile: original, selectSavedProfile: selectSavedProfile,
                                              privateProxyPassword: try model.profileProxyPassword(for: values),
                                              pendingCookieImport: pendingCookies, creating: values.selectedNewOptions, accountSecrets: values.accountSecrets)
            }
            if !isNew && !draft.changed.isEmpty {
                guard cookieDraft != nil else { throw ProfileCookieError.unavailable }
                try await model.saveWithCookies(draft, for: profile, saveMetadata: saveMetadata)
            } else {
                try await saveMetadata()
            }
            accept(model.profile(profile.id) ?? profile)
            if isNew, let cookieResult {
                let detail = cookieResult.skippedCount == 0
                    ? L10n.text("首次启动时将导入 %lld 条 Cookie。", cookieResult.cookies.count)
                    : L10n.text("首次启动时将导入 %lld 条 Cookie，跳过 %lld 条无效项。", cookieResult.cookies.count, cookieResult.skippedCount)
                model.message = ManagerModel.Message(title: L10n.text("环境已创建"), detail: detail)
            }
            return true
        } catch ProfileEditorError.changedExternally {
            model.reload()
            errorText = ProfileEditorError.changedExternally.localizedDescription
            return false
        } catch {
            errorField = ProfileEditorField.containing(error, values: values)
            errorText = DisplayText.describe(error)
            return false
        }
    }
}
