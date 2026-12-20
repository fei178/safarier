import SwiftUI
import SafarierCore

struct ProfileListQuickEditor: View {
    @ObservedObject var model: ManagerModel
    let profile: Profile
    let field: ProfileQuickField
    @Environment(\.dismiss) private var dismiss
    @State private var value: String
    @State private var error: String?
    @FocusState private var focused: Bool

    init(model: ManagerModel, profile: Profile, field: ProfileQuickField) {
        self.model = model
        self.profile = profile
        self.field = field
        _value = State(initialValue: profile[keyPath: field.keyPath])
    }

    private var title: String { field == .name ? L10n.text("名称") : L10n.text("备注") }

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            HStack {
                Text(title).font(.title2.bold())
                Spacer()
                Button { dismiss() } label: { Image(systemName: "xmark").frame(width: 22, height: 22) }
                    .buttonStyle(.plain).help("关闭").accessibilityLabel("关闭")
            }
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 16) {
                GridRow {
                    Text("环境编号").gridColumnAlignment(.trailing)
                    if let number = model.profileNumbers[profile.id] { ProfileNumberBadge(number: number) }
                }
                GridRow(alignment: .top) {
                    Text(title).padding(.top, 10)
                    VStack(alignment: .leading, spacing: 4) {
                        VStack(alignment: .leading, spacing: 2) {
                            if field == .name {
                                TextField("名称", text: $value).labelsHidden().textFieldStyle(.plain)
                                    .focused($focused).onSubmit(save)
                                Spacer(minLength: 3)
                                Text(L10n.text("%lld / %lld", value.count, Profile.maxNameLength))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(value.count > Profile.maxNameLength ? Color.red : .secondary)
                                    .frame(maxWidth: .infinity, alignment: .trailing)
                            } else {
                                TextEditor(text: $value).font(.system(size: 14)).lineSpacing(4)
                                    .scrollContentBackground(.hidden).autocorrectionDisabled()
                                    .focused($focused).accessibilityLabel("备注")
                            }
                        }
                        .padding(field == .notes ? 12 : 8).frame(maxWidth: .infinity)
                        .frame(height: field == .notes ? 248 : 76)
                        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 5))
                        .overlay(RoundedRectangle(cornerRadius: 5)
                            .strokeBorder(focused ? Color.accentColor : Color.secondary.opacity(0.4)))
                        if let error { Text(error).foregroundStyle(.red).font(.caption) }
                    }.frame(width: field == .notes ? 560 : nil)
                }
                GridRow {
                    Color.clear.gridCellUnsizedAxes([.vertical, .horizontal])
                    HStack(spacing: 14) {
                        Button("确定", action: save).buttonStyle(ProfileConfirmStyle())
                            .keyboardShortcut(.return, modifiers: field == .name ? [] : .command)
                        Button("取消") { dismiss() }.buttonStyle(.plain).foregroundStyle(.secondary).keyboardShortcut(.cancelAction)
                    }.controlSize(.large)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 15)
        }
        .padding(24).frame(width: field == .notes ? 740 : 560)
        .task { await Task.yield(); focused = true }
        .onExitCommand { dismiss() }
        .onChange(of: value) { error = nil }
    }

    private func save() {
        do {
            try model.updateProfileField(field, for: profile, value: value)
            dismiss()
        } catch { self.error = DisplayText.describe(error) }
    }
}
