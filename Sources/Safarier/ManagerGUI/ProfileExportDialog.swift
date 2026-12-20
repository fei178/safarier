import AppKit
import SwiftUI
import UniformTypeIdentifiers
import SafarierCore

struct ProfileExportDialog: View {
    let target: ProfileExportTarget
    @Environment(\.dismiss) private var dismiss
    @State private var format = ProfileExportFormat.xlsx
    @State private var selected = Set(ProfileExportField.allCases)
    @State private var section = ProfileExportField.Section.browser
    @State private var saving = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("导出").font(.system(size: 19, weight: .semibold))
                Spacer()
                Button { dismiss() } label: { Image(systemName: "xmark").frame(width: 28, height: 28) }
                    .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("关闭")
            }.padding(.horizontal, 24).frame(height: 60)
            Divider()
            VStack(alignment: .leading, spacing: 22) {
                ProfileSelectionNumbers(numbers: target.rows.compactMap(\.number))
                ProxyFormRow("文件类型") {
                    Picker("文件类型", selection: $format) {
                        ForEach(ProfileExportFormat.allCases, id: \.self) { Text($0.title).tag($0) }
                    }.labelsHidden().pickerStyle(.radioGroup).horizontalRadioGroupLayout()
                }
                ProxyFormRow("导出内容") {
                    VStack(alignment: .leading, spacing: 16) {
                        Picker("导出内容", selection: $section) {
                            ForEach(ProfileExportField.Section.allCases, id: \.self) { Text($0.title).tag($0) }
                        }.labelsHidden().pickerStyle(.segmented)
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .leading), count: 3), alignment: .leading, spacing: 12) {
                            ForEach(ProfileExportField.allCases.filter { $0.section == section }, id: \.self) { field in
                                Toggle(field.title, isOn: Binding(get: { selected.contains(field) }, set: {
                                    if $0 { selected.insert(field) } else { selected.remove(field) }
                                })).toggleStyle(.checkbox)
                            }
                        }
                    }
                }
                if let error { Text(error).foregroundStyle(.red).padding(.leading, 124) }
                HStack(spacing: 22) {
                    Button("确定", action: chooseFile).buttonStyle(ProfileConfirmStyle()).keyboardShortcut(.defaultAction)
                        .disabled(selected.isEmpty)
                    Button("取消") { dismiss() }.buttonStyle(.plain).foregroundStyle(.secondary).keyboardShortcut(.cancelAction)
                    if saving { ProgressView().controlSize(.small) }
                }.padding(.leading, 124)
            }.padding(24)
        }.frame(width: 740).background(Color(nsColor: .textBackgroundColor)).disabled(saving).interactiveDismissDisabled(saving)
    }

    private func chooseFile() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: format.rawValue) ?? .data]
        panel.nameFieldStringValue = "\(L10n.applicationName).\(format.rawValue)"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let fields = ProfileExportField.allCases.filter { selected.contains($0) }
        let format = format
        saving = true
        Task { @MainActor in
            defer { saving = false }
            do {
                try await Task.detached { [target] in try target.write(fields: fields, format: format, to: url) }.value
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}
