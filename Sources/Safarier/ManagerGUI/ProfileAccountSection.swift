import SwiftUI
import SafarierCore

struct ProfileAccountDraft: Equatable, Identifiable {
    var account: ProfilePlatformAccount
    var password = ""
    var twoFactor = ""
    let newPasswordReference = UUID()
    let newTwoFactorReference = UUID()
    var id: UUID { account.id }

    func validated() throws -> ProfilePlatformAccount {
        guard let domain = ProfilePlatformAccount.domain(account.platform) else { throw ProfileAccountError.invalidPlatform }
        var value = account
        value.platform = domain
        value.username = value.username.trimmingCharacters(in: .whitespacesAndNewlines)
        if !password.isEmpty { value.passwordReference = newPasswordReference }
        if !twoFactor.isEmpty { value.twoFactorReference = newTwoFactorReference }
        return value
    }
}

struct ProfileAccountSection: View {
    @Binding var accounts: [ProfileAccountDraft]

    var body: some View {
        ProfileFormSection {
            ForEach(Array(accounts.enumerated()), id: \.element.id) { index, account in
                let draft = Binding<ProfileAccountDraft>(get: { accounts.first { $0.id == account.id } ?? account }, set: { updated in
                    if let position = accounts.firstIndex(where: { $0.id == account.id }) { accounts[position] = updated }
                })
                HStack {
                    VStack(spacing: 12) {
                        ProfileFormRow(LocalizedStringKey(L10n.text("账号平台 %lld", index + 1))) {
                            HStack {
                                TextField("平台域名", text: draft.account.platform).labelsHidden()
                                Menu {
                                    ForEach(ProfilePlatformAccount.presets, id: \.self) { domain in
                                        Button(domain) { draft.account.platform.wrappedValue = domain }
                                    }
                                    Button("其他") { draft.account.platform.wrappedValue = "" }
                                } label: { Image(systemName: "chevron.down") }
                                .menuIndicator(.hidden).fixedSize().accessibilityLabel("选择平台")
                            }
                        }
                        ProfileFormRow("用户账号") { TextField("请输入账号", text: draft.account.username).labelsHidden() }
                        ProfileFormRow("用户密码") {
                            secretField("请输入密码", value: draft.password, reference: draft.account.passwordReference)
                        }
                        ProfileFormRow("2FA 密钥") {
                            secretField("请输入密钥", value: draft.twoFactor, reference: draft.account.twoFactorReference)
                        }
                    }.padding(14).background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
                    Button { accounts.removeAll { $0.id == account.id } } label: { Image(systemName: "trash") }
                        .buttonStyle(.borderless).accessibilityLabel("移除账号")
                }.frame(maxWidth: 570, alignment: .leading)
            }
            Menu {
                ForEach(ProfilePlatformAccount.presets, id: \.self) { domain in
                    Button(domain) { add(domain) }
                }
                Button("其他") { add("") }
            } label: {
                Label("添加账号", systemImage: "plus.circle").frame(maxWidth: .infinity)
            }.frame(maxWidth: 540)
        } header: { Text("账号平台") } footer: { EmptyView() }
    }

    private func add(_ domain: String) {
        accounts.append(ProfileAccountDraft(account: ProfilePlatformAccount(platform: domain)))
    }

    private func secretField(_ placeholder: LocalizedStringKey, value: Binding<String>, reference: Binding<UUID?>) -> some View {
        HStack {
            SecureField(reference.wrappedValue == nil ? placeholder : "已保存，输入以替换", text: value).labelsHidden()
            if reference.wrappedValue != nil {
                Button("清除") { reference.wrappedValue = nil; value.wrappedValue = "" }
                    .buttonStyle(.borderless)
            }
        }
    }
}
