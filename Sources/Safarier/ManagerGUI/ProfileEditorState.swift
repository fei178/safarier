import SwiftUI
import SafarierCore
import SafarierNetwork

enum ProfileProxySource: Hashable {
    case currentEnvironment
    case saved
}

/// 新建与详情页共用的表单值；未完成或无效的输入只留在内存中。
struct ProfileEditorValues: Equatable {
    var name: String
    var mode: ProfileMode
    var languageSource: ProfileEditorView.RegionSource
    var languages: String
    var timeZoneSource: ProfileEditorView.RegionSource
    var timeZone: String
    var startupTabs: [StartupTabDraft]
    var outboundKind: ProfileEditorView.OutboundKind
    var proxySource: ProfileProxySource
    var proxyID: UUID?
    var proxyKind: ProxyKind
    var proxyHost: String
    var proxyPort: String
    var proxyAuthenticationEnabled: Bool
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
        name = original?.name ?? ""
        mode = original?.mode ?? .persistent
        languageSource = original.map {
            $0.followProxyLanguages ? .proxy : $0.languages.isEmpty ? .system : .custom
        } ?? .system
        languages = original?.languages.joined(separator: ", ") ?? ""
        timeZoneSource = original.map {
            $0.followProxyTimeZone ? .proxy : $0.timeZoneIdentifier == nil ? .system : .custom
        } ?? .system
        timeZone = original?.timeZoneIdentifier ?? ""
        startupTabs = original?.startupTabs.map(StartupTabDraft.init) ?? []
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
            outboundKind = .direct
            bypassSystemProxy = false
        }
        proxyID = original?.proxyID
        proxySource = original?.privateProxy == nil && original?.proxyID != nil ? .saved : .currentEnvironment
        proxyKind = original?.privateProxy?.kind ?? .socks5
        proxyHost = original?.privateProxy?.host ?? ""
        proxyPort = original?.privateProxy.map { String($0.port) } ?? "1080"
        proxyAuthenticationEnabled = original?.privateProxy?.username != nil
        proxyUsername = original?.privateProxy?.username ?? ""
        proxyPassword = ""
        cookieText = ""
        cookieDomain = ""
        subscriptionID = original?.subscriptionID
        nodeName = original?.nodeName
        deviceModel = original?.deviceModel
        spi = original?.spi ?? ProfileEditorView.defaultSPI(for: .persistent)
        hideApplePayCardStatus = original?.hideApplePayCardStatus ?? true
        notes = original?.notes ?? ""
    }

    mutating func applyProxyConnection(_ parsed: ParsedProxyString) {
        proxyHost = parsed.host
        proxyPort = String(parsed.port)
        if let kind = parsed.kind { proxyKind = kind }
        proxyAuthenticationEnabled = parsed.username != nil
        proxyUsername = parsed.username ?? ""
        proxyPassword = parsed.password ?? ""
    }

    func privateProxy() throws -> ProfileProxy {
        guard let port = Int(proxyPort), (1...65535).contains(port) else {
            throw ProxyManagementError.invalidPort
        }
        let username = proxyUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        if proxyAuthenticationEnabled, username.isEmpty { throw ProxyManagementError.emptyUsername }
        return ProfileProxy(kind: proxyKind, host: proxyHost.trimmingCharacters(in: .whitespacesAndNewlines),
                            port: port, username: proxyAuthenticationEnabled ? username : nil)
    }

    func profile(original: Profile?) throws -> Profile {
        let tabs = try startupTabs.enumerated().map { try $0.element.validatedTab(at: $0.offset) }

        if outboundKind == .direct, languageSource == .proxy || timeZoneSource == .proxy {
            throw ProfileEditorError.invalid(L10n.text("「跟随代理」需要选择独立代理或订阅节点。"))
        }
        if let message = ProfileEditorView.customRegionError(languageSource: languageSource, languages: languages, timeZoneSource: timeZoneSource, timeZone: timeZone) {
            throw ProfileEditorError.invalid(message)
        }

        var profile = original ?? Profile(name: name, mode: mode)
        profile.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        profile.followProxyLanguages = languageSource == .proxy
        profile.languages = languageSource != .custom ? [] : languages.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        profile.followProxyTimeZone = timeZoneSource == .proxy
        let zone = timeZone.trimmingCharacters(in: .whitespacesAndNewlines)
        profile.timeZoneIdentifier = timeZoneSource != .custom || zone.isEmpty ? nil : zone
        profile.startupTabs = tabs
        switch outboundKind {
        case .custom:
            profile.setOutbound(.customSingbox(customJSON))
        case .direct:
            profile.setOutbound(.direct(bypassSystemProxy: bypassSystemProxy))
        case .proxy:
            if proxySource == .currentEnvironment {
                profile.setOutbound(.privateProxy(try privateProxy()))
            } else if let proxyID {
                profile.setOutbound(.proxy(proxyID))
            } else {
                throw ProfileEditorError.invalid(L10n.text("请选择代理。"))
            }
        case .node:
            guard let subscriptionID, let nodeName else {
                throw ProfileEditorError.invalid(L10n.text("请选择订阅和节点。"))
            }
            profile.setOutbound(.subscriptionNode(subscriptionID: subscriptionID, nodeName: nodeName))
        }
        profile.deviceModel = deviceModel
        profile.spi = spi
        profile.hideApplePayCardStatus = hideApplePayCardStatus
        profile.notes = notes.trimmingCharacters(in: .whitespacesAndNewlines)

        try profile.validate()
        return profile
    }
}

enum ProfileEditorError: LocalizedError {
    case invalid(String)
    case changedExternally

    var errorDescription: String? {
        switch self {
        case .invalid(let message): return message
        case .changedExternally: return L10n.text("环境已在其他位置修改，请先还原为最新设置，再重新编辑。")
        }
    }
}

/// 由管理器按环境 ID 保留，切换详情页不会丢失草稿；新建表单独立持有。
@MainActor
final class ProfileEditorState: ObservableObject {
    @Published var values: ProfileEditorValues
    @Published private(set) var original: Profile?
    @Published var errorText: String?
    @Published private(set) var isSaving = false
    var userToggledWebRTC = false

    init(original: Profile?) {
        self.original = original
        values = ProfileEditorValues(original: original)
    }

    func copyForEditing() -> ProfileEditorState {
        let draft = ProfileEditorState(original: original)
        draft.values = values
        draft.userToggledWebRTC = userToggledWebRTC
        draft.errorText = errorText
        return draft
    }

    var hasChanges: Bool {
        guard let original else { return true }
        return (try? values.profile(original: original)) != original
            || (values.outboundKind == .proxy && values.proxySource == .currentEnvironment
                && values.proxyAuthenticationEnabled && !values.proxyPassword.isEmpty)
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
        values = ProfileEditorValues(original: profile)
        userToggledWebRTC = false
        errorText = nil
    }

    @discardableResult
    func save(using model: ManagerModel, selectSavedProfile: Bool,
              executableURL: URL = SingboxProcessManager.defaultExecutableURL) async -> Bool {
        guard !isSaving else { return false }
        errorText = nil
        isSaving = true
        defer { isSaving = false }
        do {
            let profile = try values.profile(original: original)
            let rawCookies = values.cookieText.trimmingCharacters(in: .whitespacesAndNewlines)
            let cookieResult = original == nil && !rawCookies.isEmpty
                ? try CookieImportParser.parse(rawCookies, defaultDomain: values.cookieDomain)
                : nil
            let pendingCookies = cookieResult.map { _ in
                PendingCookieImport(raw: rawCookies, targetDomain: values.cookieDomain)
            }
            try await model.saveValidated(profile, isNew: original == nil, executableURL: executableURL,
                                          expectedProfile: original, selectSavedProfile: selectSavedProfile,
                                          privateProxyPassword: values.proxyPassword.isEmpty ? nil : values.proxyPassword,
                                          pendingCookieImport: pendingCookies)
            accept(model.profile(profile.id) ?? profile)
            if let cookieResult {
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
            errorText = DisplayText.describe(error)
            return false
        }
    }
}
