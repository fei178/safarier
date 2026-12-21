import AppKit
import SwiftUI
import WebKit
import SafarierCore
import SafarierWebKit

extension ProfilePlatformAccount {
    /// 平台预设通常不写 www；除此以外登录子域必须单独配置。
    func matchesLoginHost(_ host: String) -> Bool {
        platform == host || "www." + platform == host
    }

    static func loginHost(_ url: URL?) -> String? {
        guard let url, url.scheme?.lowercased() == "https", url.port == nil || url.port == 443,
              url.user == nil, url.password == nil, let host = url.host else { return nil }
        return domain(host)
    }
}

/// 页面加载时只用 WebKit 原生主文档查询。选择条件只含已经校验的域名，不含账号或密码。
@MainActor
struct WebsiteLoginForm {
    private let username: String
    private let password: String
    private let verificationCode: String

    init(host: String) {
        // 限制到本站表单；外部关联、改写提交地址、注册及重置密码表单均不自动填。
        let action = #":is(:not([action]),[action=""],[action^="/"]:not([action^="//"],[action*="\\"]),[action^="https://\#(host)/" i])"#
        let form = ":root:not(:has(base[href])) form" + action + ":not(:has([formaction],[autocomplete~='new-password' i],input[type=password] ~ input[type=password]))"
        let hidden = ":is([hidden],[inert],[aria-hidden=true],[style*='opacity:0'],[style*='opacity: 0'])"
        let editable = "input:enabled:not([form],[readonly],\(hidden),\(hidden) *,:autofill)"
        let otp = ":is([autocomplete~='one-time-code' i],[name=otp i],[name=otpCode i],[name=totp i])"
        let input = editable + ":not(\(otp))"
        let user = input + ":is([type=email],[type=text],[type=tel],:not([type])):not([autocomplete~='new-password' i])"
        let pass = input + "[type=password]:is(:not([autocomplete]),[autocomplete=''],[autocomplete=on],[autocomplete=off],[autocomplete~='current-password' i])"
        let paired = form + ":has(input[type=password])"
        let standalone = ":not(form *)"
        let usernameStep = ":is([autocomplete~='username' i],[name=username i],[name=login i])"
        let signIn = ":is([action*='login' i],[action*='signin' i],[id*='login' i],[id*='signin' i])"
        username = "\(paired) \(user), \(form) \(user)\(usernameStep), \(form)\(signIn) \(user):is([name=email i],[type=email]), \(user)\(standalone)\(usernameStep)"
        password = "\(form):not([method=get i]) \(pass), \(pass)\(standalone)[autocomplete~='current-password' i]"
        verificationCode = "\(form):not([method=get i]) \(editable)\(otp), \(editable)\(standalone)\(otp)"
    }

    private func visible(_ selector: String, in webView: BrowserWebView) async throws -> Bool {
        try Task.checkCancellation()
        let rect = try await WebViewSPI.elementBounds(matching: selector, in: webView)
        return !rect.isEmpty && webView.bounds.contains(CGPoint(x: rect.midX, y: rect.midY))
    }

    func isPresent(in webView: BrowserWebView) async throws -> Bool {
        try await visible("\(username), \(password)", in: webView)
    }

    func requestsVerificationCode(in webView: BrowserWebView) async throws -> Bool {
        try await visible(verificationCode, in: webView)
    }

    func focusedField(in webView: BrowserWebView) async throws -> BrowserWebView.LoginField? {
        if try await visible(":is(\(username)):focus", in: webView) {
            return try await visible(password, in: webView) ? .pair : .username
        }
        if try await visible(":is(\(password)):focus", in: webView) { return .password }
        if try await visible(":is(a[href],button):focus", in: webView) { return .navigation }
        if try await WebViewSPI.elementBounds(matching: ":focus", in: webView).isNull { return .page }
        return nil
    }
}

enum WebsiteLoginError: LocalizedError {
    case duplicate, focus, changed

    var errorDescription: String? {
        switch self {
        case .duplicate: return L10n.text("这个账号已保存。请返回列表，点铅笔更新密码。")
        case .focus: return L10n.text("请先点网页上的账号或登录密码框，再按 ⇧⌘L。")
        case .changed: return L10n.text("网页或账号已变更，请重新选择。")
        }
    }
}

extension BrowserWebView {
    enum LoginField: String { case page, navigation, username, pair, password }

    /// 只在用户点「填充」或按快捷键后，像「搜索所选文字」一样在主文档的独立世界只读检查。
    /// 不读取任何输入值，不给页面安装监听器；凭据只交给 WebKit 的原生文本输入。
    func loginField(on host: String) async -> LoginField? {
        let script = """
        (() => {
          if (!document.hasFocus() || document.hidden || window.origin !== location.origin || location.protocol !== 'https:') return null;
          const field = document.activeElement;
          if (field && field === document.body && !field.isContentEditable) return [location.host, 'page'];
          if (!(field instanceof HTMLInputElement) || field.matches(':disabled') || field.readOnly) return null;
          const rect = field.getBoundingClientRect();
          if (!rect.width || !rect.height || field.checkVisibility?.({checkOpacity:true, checkVisibilityCSS:true}) === false ||
              document.elementFromPoint(rect.x + rect.width / 2, rect.y + rect.height / 2) !== field) return null;
          const form = field.form;
          if (form && new URL(form.action, document.baseURI).origin !== location.origin) return null;
          const hint = field.autocomplete.toLowerCase().split(' ').filter(s => s !== 'webauthn').pop();
          const passwords = Array.from(form ? form.elements : document.querySelectorAll('input')).filter(e => e.type === 'password');
          if (field.type === 'password') {
            if (hint && !['on', 'off', 'current-password'].includes(hint)) return null;
            if (passwords.length > 1 && hint !== 'current-password') return null;
            return [location.host, 'password'];
          }
          if (!['text', 'email', 'tel'].includes(field.type) || (hint && !['on', 'off', 'username', 'email', 'tel'].includes(hint))) return null;
          if (field.type === 'text' && !['username', 'email', 'tel'].includes(hint) && !passwords.length &&
              !/user|login|email|phone|account/i.test(field.name + ' ' + field.id)) return null;
          return [location.host, passwords.length === 1 && passwords[0].form === form ? 'pair' : 'username'];
        })()
        """
        guard let result = try? await evaluateJavaScript(script, in: nil, contentWorld: .defaultClient) as? [String],
              result.first == host, let kind = result.last else { return nil }
        return LoginField(rawValue: kind)
    }

    /// 只向本 WebView 走一步正常 Tab 顺序；下一项未必是密码框，填充前仍需核对类型。
    func advanceLoginField() {
        guard let window, let tab = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48) else { return }
        keyDown(with: tab)
    }
}

struct WebsiteLoginsPopover: View {
    let host: String
    let profileName: String
    let logins: [ProfilePlatformAccount]
    let verification: Bool
    let credentials: any CredentialStore
    let fill: (ProfilePlatformAccount) -> Void
    let save: (ProfileAccountDraft, ProfilePlatformAccount?, Bool) throws -> Void
    @State private var editing: ProfilePlatformAccount?
    @State private var adding = false
    @State private var showingCodes = false
    @State private var username = ""
    @State private var password = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "key.fill").font(.title2).foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: host).font(.headline).lineLimit(2).truncationMode(.middle).help(host)
                    Text(L10n.text("当前环境：%@", profileName)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
            }
            Divider()
            if verification || showingCodes {
                Text("2FA 验证码").font(.headline)
                let accounts = logins.filter { $0.twoFactorReference != nil }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(accounts) { login in
                            if let reference = login.twoFactorReference {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(verbatim: login.username.isEmpty ? login.platform : login.username).lineLimit(1)
                                    AccountCodeView(reference: reference, credentials: credentials).id(reference)
                                }.frame(height: 58)
                            }
                        }
                    }
                }.frame(height: CGFloat(min(accounts.count, 4)) * 58).scrollBounceBehavior(.basedOnSize)
                if !verification { Button("返回") { showingCodes = false }.buttonStyle(.link) }
            } else if adding || editing != nil || logins.isEmpty {
                editor
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(logins) { login in
                            HStack(spacing: 12) {
                                Button { fill(login) } label: {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(verbatim: login.username.isEmpty ? "—" : login.username).fontWeight(.medium).lineLimit(1)
                                            Text(verbatim: login.platform).font(.caption).foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        Text("填充").foregroundStyle(.tint)
                                    }.contentShape(Rectangle())
                                }.buttonStyle(.plain).disabled(login.username.isEmpty && !login.hasPassword)
                                Button { editing = login; username = login.username } label: { Image(systemName: "pencil") }
                                    .buttonStyle(.borderless).help("更新密码").accessibilityLabel("更新密码")
                            }.frame(height: 46)
                        }
                    }
                }.frame(height: CGFloat(min(logins.count, 5)) * 46).scrollBounceBehavior(.basedOnSize)
                Divider()
                HStack {
                    Button("添加账号", systemImage: "plus") { adding = true }.buttonStyle(.link)
                    Spacer()
                    if logins.contains(where: { $0.twoFactorReference != nil }) {
                        Button("2FA 验证码") { showingCodes = true }.buttonStyle(.link)
                    }
                }
                Text("只有一个匹配账号时，打开登录页会自动填充，不会自动提交。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }.padding(16).frame(width: 344).fixedSize()
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("用户名", text: $username).autocorrectionDisabled().disabled(editing?.username.isEmpty == false)
            TextField("密码", text: $password).autocorrectionDisabled()
            Text("保存到当前环境的「账号平台」，密码以明文保存在环境资料中。关闭环境后仍保留。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let error {
                Text(verbatim: error).foregroundStyle(.red).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if !logins.isEmpty {
                    Button("取消") { adding = false; editing = nil; username = ""; password = ""; error = nil }
                }
                Spacer()
                Group {
                    Button("保存") { submit(fill: false) }
                    Button("保存并填充") { submit(fill: true) }.keyboardShortcut(.defaultAction)
                }.disabled(password.isEmpty || username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.textFieldStyle(.roundedBorder)
    }

    private func submit(fill: Bool) {
        var account = editing ?? ProfilePlatformAccount(platform: host)
        account.username = username
        do {
            try save(ProfileAccountDraft(account: account, password: password), editing, fill)
            password = ""
        } catch { self.error = DisplayText.describe(error) }
    }
}
