import SwiftUI
import SafarierCore

struct ProfileTagManager: View {
    @ObservedObject var model: ManagerModel
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var original: ProfileTag?
    @State private var editing = false
    @State private var name = ""
    @State private var color = ProfileTagColor.sky
    @State private var deletion: ProfileTag?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("标签管理").font(.title2.bold())
                Spacer()
                Button { dismiss() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain).accessibilityLabel("关闭")
            }
            if editing {
                ProfileFormRow("标签名称") { TextField("标签名称", text: $name).labelsHidden() }
                ProfileFormRow("颜色") { TagSwatches(selection: $color) }
                HStack {
                    Button("确定") { save() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    Button("取消") { editing = false; error = nil }.keyboardShortcut(.cancelAction)
                }
            } else {
                HStack {
                    TextField("查找标签", text: $query)
                    Button("创建标签") { edit(nil) }
                }
                List(model.organization.tags.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }) { tag in
                    HStack {
                        ProfileTagBadge(tag: tag)
                        Spacer()
                        Button("编辑") { edit(tag) }
                        Button("删除") { deletion = tag }
                    }.buttonStyle(.borderless)
                }.frame(height: 220)
            }
            if let error { Text(error).foregroundStyle(.red) }
        }.padding(24).frame(width: 460)
        .alert("删除标签", isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } }),
               presenting: deletion) { tag in
            Button("删除", role: .destructive) {
                do { try model.workspace.profiles.removeTag(tag); model.reload() }
                catch { self.error = error.localizedDescription }
            }
            Button("取消", role: .cancel) {}
        } message: { tag in Text(L10n.text("从所有环境移除标签「%@」？", tag.name)) }
    }

    private func edit(_ tag: ProfileTag?) {
        original = tag
        name = tag?.name ?? ""
        color = tag?.color ?? .sky
        error = nil
        editing = true
    }

    private func save() {
        do {
            try model.workspace.profiles.saveTag(ProfileTag(id: original?.id ?? UUID(), name: name, color: color), replacing: original)
            model.reload()
            editing = false
            error = nil
        } catch { self.error = error.localizedDescription }
    }
}
