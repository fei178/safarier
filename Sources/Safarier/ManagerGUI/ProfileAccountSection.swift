import SwiftUI
import SafarierCore

struct ProfileAccountDraft: Equatable, Identifiable {
    var account: ProfilePlatformAccount
    var password = ""
    var twoFactor = ""
    let newTwoFactorReference = UUID()
    var id: UUID { account.id }

    init(account: ProfilePlatformAccount, password: String? = nil, twoFactor: String = "") {
        self.account = account
        self.password = password ?? account.password ?? ""
        self.twoFactor = twoFactor
    }

    func addSecrets(to secrets: inout [UUID: String]) {
        if !twoFactor.isEmpty { secrets[newTwoFactorReference] = twoFactor }
    }

    func validated(original: ProfilePlatformAccount?) throws -> ProfilePlatformAccount {
        guard let domain = ProfilePlatformAccount.domain(account.platform) else { throw ProfileAccountError.invalidPlatform }
        var value = account
        value.platform = domain
        if value.username != original?.username {
            value.username = value.username.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        value.password = password.isEmpty ? nil : password
        if !password.isEmpty { value.passwordReference = nil }
        if !twoFactor.isEmpty { value.twoFactorReference = newTwoFactorReference }
        return value
    }
}

struct ProfileAccountSection: View {
    let model: ManagerModel
    @Binding var accounts: [ProfileAccountDraft]
    var inSheet = false
    @State private var removal: ProfileAccountDraft?

    var body: some View {
        if inSheet { fields }
        else {
            ProfileFormSection { fields } header: { Text("账号平台") } footer: { EmptyView() }
        }
    }

    private var fields: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Array(accounts.enumerated()), id: \.element.id) { index, account in
                let draft = Binding<ProfileAccountDraft>(get: { accounts.first { $0.id == account.id } ?? account }, set: { updated in
                    if let position = accounts.firstIndex(where: { $0.id == account.id }) { accounts[position] = updated }
                })
                HStack(spacing: 14) {
                    VStack(spacing: inSheet ? 22 : 12) {
                        row(LocalizedStringKey(L10n.text("账号平台 %lld", index + 1))) {
                            PlatformIcon(domain: account.account.platform)
                            TextField("平台域名", text: draft.account.platform).labelsHidden()
                            Menu {
                                platforms { draft.account.platform.wrappedValue = $0 }
                            } label: { Image(systemName: "chevron.down") }
                            .menuIndicator(.hidden).menuStyle(.borderlessButton).fixedSize().accessibilityLabel("选择平台")
                        }
                        row("用户账号") { TextField("请输入账号", text: draft.account.username).labelsHidden() }
                        row("用户密码") {
                            accountField("请输入密码", value: draft.password, reference: draft.account.passwordReference)
                        }
                        row("2FA 密钥") {
                            accountField("请输入密钥", value: draft.twoFactor, reference: draft.account.twoFactorReference)
                        }
                    }
                    .padding(inSheet ? 22 : 14).background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
                    Button { removal = account } label: { Image(systemName: "trash") }
                        .buttonStyle(.borderless).accessibilityLabel("移除账号").help("移除账号")
                }
            }
            Menu { platforms(add) } label: {
                Label("添加账号", systemImage: "plus.circle").frame(maxWidth: .infinity).frame(height: 40).contentShape(Rectangle())
                    .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(.secondary.opacity(0.45), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
            }.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).padding(.trailing, 30)
        }.frame(maxWidth: inSheet ? 525 : 570, alignment: .leading)
            .alert(item: $removal) { draft in
                Alert(title: Text("移除此账号？"), message: Text("保存后，此环境将不再保留该账号及其密码和 2FA 密钥。"),
                      primaryButton: .destructive(Text("移除账号")) { accounts.removeAll { $0.id == draft.id } },
                      secondaryButton: .cancel(Text("取消")))
            }
    }

    @ViewBuilder private func accountField(_ prompt: LocalizedStringKey, value: Binding<String>, reference: Binding<UUID?>) -> some View {
        let key = reference.wrappedValue.map(ProfilePlatformAccount.credentialKey(for:))
        CredentialField(model: model, key: key, replacement: value, prompt: prompt,
                        accountReference: reference.wrappedValue).id(key)
        if key != nil {
            Button("清除") { reference.wrappedValue = nil; value.wrappedValue = "" }.buttonStyle(.borderless)
        }
    }

    private func row<Content: View>(_ label: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: inSheet ? 22 : 12) {
            Text(label).frame(width: inSheet ? 100 : 86, alignment: .trailing)
            HStack(spacing: 6) { content() }.textFieldStyle(.plain).accountInput()
        }
    }

    @ViewBuilder private func platforms(_ choose: @escaping (String) -> Void) -> some View {
        ForEach(ProfilePlatformAccount.presets, id: \.self) { domain in Button(domain) { choose(domain) } }
        Button("其他") { choose("") }
    }

    private func add(_ domain: String) {
        accounts.append(ProfileAccountDraft(account: ProfilePlatformAccount(platform: domain)))
    }
}

extension View {
    func accountInput() -> some View {
        padding(.horizontal, 10).frame(maxWidth: .infinity, minHeight: 40)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color(nsColor: .separatorColor)))
    }
}

/// 显示已有值不算修改。只有实际输入才进入草稿；留空保留旧值，移除账号凭据走「清除」。
struct CredentialField: View {
    let model: ManagerModel
    let key: String?
    var replacement: Binding<String>?
    var prompt: LocalizedStringKey = "密码"
    var accountReference: UUID?
    @State private var saved: String?
    @State private var unavailable: LocalizedStringKey?
    @State private var erased = false

    private var placeholder: LocalizedStringKey {
        if let unavailable { return unavailable }
        if accountReference != nil { return "已配置，留空保留" }
        return key == nil ? prompt : "已保存，输入以替换"
    }

    var body: some View {
        HStack(spacing: 4) {
            if let replacement {
                TextField(prompt, text: Binding(get: {
                    replacement.wrappedValue.isEmpty && !erased ? saved ?? "" : replacement.wrappedValue
                }, set: { text in
                    erased = text.isEmpty
                    replacement.wrappedValue = text == saved ? "" : text
                }), prompt: Text(placeholder))
                .labelsHidden().autocorrectionDisabled()
            } else if let saved {
                Text(verbatim: saved).textSelection(.enabled)
                AccountCopyButton("复制密码", sensitive: true) { saved }
            } else if let unavailable {
                Text(unavailable).foregroundStyle(.secondary)
            } else {
                Text(verbatim: "…")
            }
        }
        .privacySensitive()
        .task(id: key) {
            saved = nil
            erased = false
            unavailable = nil
            await load()
        }
        .onDisappear {
            if accountReference != nil { saved = nil }
        }
    }

    @MainActor private func load() async {
        guard let key else { return }
        do {
            saved = try await model.credentialPreview(for: key)
            unavailable = saved == nil ? "未找到原值" : nil
        } catch {
            guard !Task.isCancelled else { return }
            unavailable = replacement == nil ? "密码不可用" : "无法读取原值，可重新填写或留空保留"
        }
    }
}

struct PlatformIcon: View {
    let domain: String
    var body: some View {
        Text(verbatim: String(domain.dropFirst(domain.hasPrefix("www.") ? 4 : 0).prefix(1)))
            .font(.system(size: 15, weight: .bold, design: .serif)).frame(width: 16, height: 16)
            .overlay(alignment: .bottom) {
                if domain == "amazon.com" || domain == "www.amazon.com" {
                    Capsule().fill(.orange).frame(width: 11, height: 2).rotationEffect(.degrees(-8))
                }
            }.help(domain)
    }
}

struct AccountCopyButton: View {
    let title: LocalizedStringKey
    let sensitive: Bool
    let value: () async throws -> String
    @State private var copying = false
    @State private var copied = false
    @State private var failed = false

    init(_ title: LocalizedStringKey, sensitive: Bool = false, value: @escaping () async throws -> String) {
        self.title = title
        self.sensitive = sensitive
        self.value = value
    }

    static func copy(_ text: String, sensitive: Bool, to board: NSPasteboard, expiresAfter: TimeInterval = 30) -> Bool {
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        if sensitive { item.setData(Data(), forType: .init("org.nspasteboard.ConcealedType")) }
        board.clearContents()
        guard board.writeObjects([item]) else { return false }
        if sensitive {
            let change = board.changeCount
            DispatchQueue.main.asyncAfter(deadline: .now() + expiresAfter) {
                if board.changeCount == change { board.clearContents() }
            }
        }
        return true
    }

    var body: some View {
        Button { copying = true } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc").foregroundStyle(.tint)
                .frame(width: 16, height: 16)
        }.buttonStyle(.plain).help(title).accessibilityLabel(title).disabled(copying)
            .alert("无法复制，请检查凭据或剪贴板。", isPresented: $failed) { Button("确定") {} }
            .task(id: copying) {
                guard copying else { return }
                defer { copying = false }
                let board = NSPasteboard.general
                let original = board.changeCount
                do {
                    let text = try await value()
                    guard !Task.isCancelled, board.changeCount == original else { return }
                    copied = Self.copy(text, sensitive: sensitive, to: board)
                    failed = !copied
                } catch { if !Task.isCancelled { failed = true } }
            }
            .task(id: copied) {
                guard copied else { return }
                try? await Task.sleep(for: .seconds(1))
                copied = false
            }
    }
}
