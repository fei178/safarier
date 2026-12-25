import SwiftUI
import SafarierCore

struct ProfileAccountQuickEditor: View {
    @ObservedObject var model: ManagerModel
    let profile: Profile
    @StateObject private var editor: ProfileEditorState
    @Environment(\.dismiss) private var dismiss
    @State private var errorText: String?

    init(model: ManagerModel, profile: Profile) {
        self.model = model
        self.profile = profile
        _editor = StateObject(wrappedValue: ProfileEditorState(original: profile))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("修改账号").font(.system(size: 19, weight: .semibold))
                Spacer()
                Button { dismiss() } label: { Image(systemName: "xmark").font(.title3).frame(width: 28, height: 28) }
                    .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("关闭").help("关闭")
            }.padding(.horizontal, 24).frame(height: 60)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    if let number = model.profileNumbers[profile.id] {
                        ProxyFormRow("环境编号") { ProfileNumberBadge(number: number) }
                    }
                    HStack(alignment: .top, spacing: 24) {
                        Text("账号平台").frame(width: 100, alignment: .trailing).padding(.top, 10)
                        ProfileAccountSection(model: model, accounts: $editor.values.accounts, inSheet: true)
                    }
                    HStack(alignment: .top, spacing: 24) {
                        Text("标签页").frame(width: 100, alignment: .trailing).padding(.top, editor.values.startupTabs.isEmpty ? 0 : 10)
                        tabs
                    }
                    if model.runState(profile.id) != .stopped {
                        Text("打开匹配的登录页时会自动填充账号。启动页签修改在下次启动时生效。")
                            .foregroundStyle(.secondary).padding(.leading, 124)
                    }
                }.padding(.horizontal, 28).padding(.vertical, 22)
            }
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                if let errorText { Text(errorText).foregroundStyle(.red) }
                HStack(spacing: 22) {
                    Button("确定", action: save).buttonStyle(ProfileConfirmStyle()).keyboardShortcut(.defaultAction)
                    Button("取消") { dismiss() }.buttonStyle(.plain).foregroundStyle(.secondary).keyboardShortcut(.cancelAction)
                }
            }.padding(.leading, 152).padding(.trailing, 24).padding(.vertical, 16)
        }
        .frame(width: 740, height: 650)
        .background(Color(nsColor: .textBackgroundColor))
        .onChange(of: editor.values) { errorText = nil }
    }

    private var tabs: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(editor.values.startupTabs) { tab in
                HStack {
                    TextField("标签页", text: StartupTabsSection.urlBinding(for: tab.id, fallback: tab.url, in: $editor.values.startupTabs))
                        .labelsHidden().textFieldStyle(.plain).accountInput()
                    Toggle("启用页签", isOn: StartupTabsSection.enabledBinding(for: tab.id, fallback: tab.isEnabled, in: $editor.values.startupTabs))
                        .labelsHidden().toggleStyle(.checkbox).help("启用页签")
                    Button { editor.values.startupTabs.removeAll { $0.id == tab.id } } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless).accessibilityLabel("删除页签").help("删除页签")
                }
            }
            Button { editor.values.startupTabs.append(StartupTabDraft()) } label: { Label("添加页签", systemImage: "plus.circle") }
                .buttonStyle(.borderless)
        }
    }

    private func save() {
        guard editor.hasChanges else { dismiss(); return }
        do {
            try model.updateProfileAccounts(for: profile, values: editor.values)
            dismiss()
        } catch { errorText = DisplayText.describe(error) }
    }
}

struct ProfileAccountCell: View {
    let model: ManagerModel
    let profile: Profile
    let select: () -> Void
    let edit: () -> Void
    @State private var activeID: UUID?

    static func displayedAccount(in accounts: [ProfilePlatformAccount], selected: UUID?) -> ProfilePlatformAccount? {
        accounts.first { $0.id == selected } ?? accounts.first { !$0.username.isEmpty }
            ?? accounts.first { $0.hasPassword || $0.twoFactorReference != nil } ?? accounts.first
    }

    var body: some View {
        let accounts = profile.accounts
        HStack(alignment: .top, spacing: 4) {
            if let account = Self.displayedAccount(in: accounts, selected: activeID) {
                if accounts.count > 1 {
                    Menu {
                        ForEach(accounts) { option in
                            Button("\(option.platform) · \(option.username)") { activeID = option.id }
                        }
                    } label: { PlatformIcon(domain: account.platform) }
                    .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("切换账号")
                } else { PlatformIcon(domain: account.platform) }
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        if account.username.isEmpty {
                            Text(verbatim: account.platform).foregroundStyle(.secondary).onTapGesture(perform: select)
                        } else {
                            Text(verbatim: account.username).help(account.platform).onTapGesture(perform: select)
                            AccountCopyButton("复制账号") { account.username }
                        }
                        editButton
                    }
                    if account.hasPassword {
                        PasswordLine(model: model, profileID: profile.id, account: account)
                            .id(account.passwordReference ?? account.id)
                    }
                }.id(account.id)
            } else {
                editButton
            }
        }.font(.callout)
    }

    private var editButton: some View {
        Button(action: edit) {
            Image(systemName: "square.and.pencil").foregroundStyle(.tint).frame(width: 17, height: 16)
        }.buttonStyle(.plain).help("修改账号").accessibilityLabel("修改账号")
    }

    private struct PasswordLine: View {
        let model: ManagerModel
        let profileID: UUID
        let account: ProfilePlatformAccount

        var body: some View {
            HStack(spacing: 4) {
                Text(verbatim: account.password ?? "")
                AccountCopyButton("复制密码", sensitive: true) {
                    try await account.resolvedPassword(in: model.credentialStore)
                }
            }
            .task(id: account.passwordReference) {
                guard account.password == nil, let reference = account.passwordReference else { return }
                do {
                    guard let value = try await model.credentialPreview(for: ProfilePlatformAccount.credentialKey(for: reference)),
                          !Task.isCancelled else { return }
                    try model.migrateAccountPassword(value, profileID: profileID, accountID: account.id, reference: reference)
                } catch {}
            }
        }
    }
}
