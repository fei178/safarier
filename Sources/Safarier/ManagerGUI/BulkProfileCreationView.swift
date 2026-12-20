import SwiftUI
import SafarierCore

struct BulkProfileCreationView: View {
    enum Method { case quick, table }
    @ObservedObject var model: ManagerModel
    @ObservedObject var batch: BulkProfileCreation
    @ObservedObject var editor: ProfileEditorState
    private var method: Method { batch.method }
    @FocusState private var focusedField: ProfileEditorField?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("批量创建环境").font(.title2.bold()).padding(.horizontal, 20).padding(.top, 16)
            Picker("创建方式", selection: $batch.method) {
                Text("快速创建").tag(Method.quick)
                Text("批量导入").tag(Method.table)
            }
            .labelsHidden().pickerStyle(.segmented).fixedSize()
            .padding(.horizontal, 20).padding(.vertical, 12)
            .disabled(batch.running || batch.total > 0)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if batch.total > 0 {
                        results
                    } else if method == .quick {
                        settings
                        ProfileProxySection(model: model, editor: editor, focusedField: $focusedField)
                        StartupTabsSection(tabs: $editor.values.startupTabs)
                    } else {
                        ProfileTableImportView(model: model, batch: batch)
                    }
                }
                .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                .disabled(batch.running)
            }
            Divider()
            HStack {
                if let error = batch.error {
                    Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.red)
                }
                Spacer()
                if batch.total > 0 {
                    Button(batch.isFilling ? L10n.text("继续补全") : L10n.text("继续创建")) { batch.reset() }.disabled(batch.running)
                    if !batch.failures.isEmpty {
                        Button("重试失败项") { Task { await batch.retry(using: model) } }.disabled(batch.running)
                    }
                    Button("返回环境列表") {
                        batch.reset()
                        model.showProfileList()
                    }.buttonStyle(.borderedProminent).disabled(batch.running)
                } else {
                    Button("取消") {
                        batch.reset()
                        model.showProfileList()
                    }.disabled(batch.running)
                    if method == .table {
                        let count = batch.importRows.filter { $0.profile != nil }.count
                        Button(batch.fillExisting ? L10n.text("补全已有环境（%lld）", count) : L10n.text("创建有效行（%lld）", count)) {
                            Task { await batch.importTable(using: model) }
                        }.buttonStyle(.borderedProminent)
                            .disabled(batch.reading || batch.running || count == 0)
                    } else {
                        Button("创建") { Task { await batch.create(using: model) } }
                            .buttonStyle(.borderedProminent).disabled(batch.running)
                    }
                }
            }.padding(14)
        }
    }

    private var settings: some View {
        ProfileFormSection {
            ProfileFormRow("环境编号") {
                Text("创建时自动分配").foregroundStyle(.secondary)
            }
            ProfileFormRow("创建数量") {
                TextField("创建数量", text: $batch.numbering.count).labelsHidden().frame(width: 110)
            }
            ProfileFormRow("名称前缀") {
                TextField("名称前缀", text: $batch.numbering.prefix).labelsHidden()
            }
            ProfileFormRow("起始序号") {
                TextField("起始序号", text: $batch.numbering.first).labelsHidden().frame(width: 110)
            }
            if let range = batch.numbering.numbers {
                ProfileFormRow("名称预览") {
                    Text(verbatim: range.lowerBound == range.upperBound ? batch.numbering.name(range.lowerBound)
                         : "\(batch.numbering.name(range.lowerBound)) … \(batch.numbering.name(range.upperBound))")
                        .lineLimit(2).foregroundStyle(.secondary)
                }
            }
            ProfileFormRow("分组") {
                ProfileOrganizationFields(catalog: model.organization, values: $editor.values)
            }
            ProfileFormRow("沙盒模式") {
                Picker("沙盒模式", selection: $editor.values.mode) {
                    Text("持久").tag(ProfileMode.persistent)
                    Text("临时").tag(ProfileMode.ephemeral)
                }.pickerStyle(.segmented).labelsHidden().fixedSize()
            }
        } header: { Text("基础设置") } footer: { Text("一次最多创建 1000 个环境。") }
    }

    private var results: some View {
        ProfileFormSection {
            ProgressView(value: Double(batch.created + batch.failures.count), total: Double(batch.total))
            Text(batch.isFilling ? L10n.text("已补全 %lld / %lld 个环境", batch.created, batch.total)
                 : L10n.text("已创建 %lld / %lld 个环境", batch.created, batch.total)).monospacedDigit()
            if !batch.failures.isEmpty {
                Text(batch.isFilling ? L10n.text("%lld 个补全失败", batch.failures.count)
                     : L10n.text("%lld 个创建失败", batch.failures.count)).foregroundStyle(.red)
                ForEach(batch.failures) { failure in
                    LabeledContent(failure.profile.name, value: failure.message)
                }
            }
        } header: { Text(batch.isFilling ? L10n.text("补全结果") : L10n.text("创建结果")) } footer: { EmptyView() }
    }

}
