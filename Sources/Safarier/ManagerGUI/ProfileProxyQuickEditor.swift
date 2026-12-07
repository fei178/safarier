import SwiftUI
import SafarierCore

struct ProfileProxyQuickEditor: View {
    @ObservedObject var model: ManagerModel
    let profile: Profile
    @StateObject private var editor: ProfileEditorState
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focusedField: ProfileEditorField?
    @State private var saving = false
    @State private var errorText: String?

    init(model: ManagerModel, profile: Profile) {
        self.model = model
        self.profile = profile
        _editor = StateObject(wrappedValue: ProfileEditorState(original: profile))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("修改代理").font(.system(size: 19, weight: .semibold))
                Spacer()
                Button { dismiss() } label: { Image(systemName: "xmark").font(.title3).frame(width: 28, height: 28) }
                    .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("关闭").help("关闭")
            }.padding(.horizontal, 24).frame(height: 56)
            Divider()
            ScrollViewReader { reader in
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        if let number = model.profileNumbers[profile.id] {
                            ProxyFormRow("环境编号") { ProfileNumberBadge(number: number) }
                        }
                        ProfileProxySection(model: model, editor: editor, focusedField: $focusedField, inSheet: true)
                        if model.runState(profile.id) != .stopped {
                            Text("这个环境正在运行，修改在下次启动时生效").foregroundStyle(.secondary)
                        }
                    }.padding(.horizontal, 28).padding(.vertical, 24)
                }.onChange(of: focusedField) {
                    if let focusedField { reader.scrollTo(focusedField, anchor: .center) }
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                if let errorText { Text(errorText).foregroundStyle(.red).textSelection(.enabled) }
                HStack(spacing: 22) {
                    Button("确定") { save() }
                        .buttonStyle(ProfileConfirmStyle())
                        .keyboardShortcut(.defaultAction)
                    Button("取消") { dismiss() }.buttonStyle(.plain)
                        .foregroundStyle(.secondary).keyboardShortcut(.cancelAction)
                    if saving { ProgressView().controlSize(.small) }
                }
            }.padding(.leading, 152).padding(.trailing, 24).padding(.vertical, 16)
        }
        .frame(width: 780, height: 550)
        .background(Color(nsColor: .textBackgroundColor))
        .disabled(saving)
        .interactiveDismissDisabled(saving)
        .onChange(of: editor.values) { errorText = nil }
    }

    private func save() {
        guard editor.hasChanges else { dismiss(); return }
        saving = true
        Task { @MainActor in
            defer { saving = false }
            do {
                try await model.updateProfileProxy(for: profile, values: editor.values)
                dismiss()
            } catch {
                if model.hasPendingEdits(profile.id) {
                    dismiss()
                    model.openProfileNetworkEditor(profile.id)
                } else {
                    focusedField = ProfileEditorField.containing(error, values: editor.values)
                    errorText = DisplayText.describe(error)
                }
            }
        }
    }
}
