import AppKit
import SwiftUI
import UniformTypeIdentifiers
import SafarierCore

struct ProfileTableImportView: View {
    @ObservedObject var model: ManagerModel
    @ObservedObject var batch: BulkProfileCreation
    @State private var targeted = false
    @State private var templateError: String?

    var body: some View {
        ProfileFormSection {
            Picker("导入方式", selection: $batch.fillExisting) {
                Text("新建环境").tag(false)
                Text("补全已有环境").tag(true)
            }.pickerStyle(.segmented).fixedSize()
            if batch.fillExisting {
                Text("重新选择原表，按平台和账号匹配。填了名称或分组时也必须一致。只补缺失的账号、密码和 2FA 密钥，不新建环境，不改已有凭据和代理。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            VStack(spacing: 10) {
                Image(systemName: "square.and.arrow.down").font(.title2)
                Text("将表格文件拖到此处")
                HStack {
                    Button("选择文件…", action: selectFile)
                    Button("粘贴表格内容") { read(.text(NSPasteboard.general.string(forType: .string) ?? "")) }
                }
            }.frame(maxWidth: .infinity, minHeight: 110)
                .background(targeted ? Color.accentColor.opacity(0.08) : .clear)
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [5])).foregroundStyle(.secondary))
                .dropDestination(for: URL.self) { urls, _ in
                    guard urls.count == 1, let url = urls.first, url.isFileURL else { return false }
                    read(.workbook(url))
                    return true
                } isTargeted: { targeted = $0 }
            HStack {
                Text("数据预览").font(.headline)
                if batch.reading { ProgressView().controlSize(.small) }
                Spacer()
                Button("下载模板", action: downloadTemplate)
            }
            if let templateError { Text(templateError).foregroundStyle(.red) }
            if !batch.importRows.isEmpty {
                let valid = batch.importRows.filter { $0.profile != nil }.count
                if batch.fillExisting {
                    let invalid = batch.importRows.filter { $0.error != nil }.count
                    Text(L10n.text("可补全 %lld 行，无需补全 %lld 行，需修正 %lld 行。", valid, batch.importRows.count - valid - invalid, invalid))
                } else {
                    Text(L10n.text("可创建 %lld 行，需修正 %lld 行。", valid, batch.importRows.count - valid))
                }
                let skipped = Set(batch.importRows.flatMap(\.skipped))
                if !skipped.isEmpty {
                    Text(L10n.text("以下列有值但不会导入：%@", ProfileImportTable.headers.filter(skipped.contains).joined(separator: ", ")))
                        .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                }
                Table(batch.importRows) {
                    TableColumn("行号") { Text(String($0.number)) }.width(40)
                    TableColumn("名称", value: \.name)
                    TableColumn("分组") { Text($0.group.isEmpty ? L10n.text("未分组") : $0.group) }
                    TableColumn("账号平台") { Text($0.account?.platform ?? "—") }
                    TableColumn("用户账号") { Text(verbatim: $0.account?.username ?? "").privacySensitive() }
                    TableColumn("密码") { row in
                        if row.error == nil, let password = row.account?.password, !password.isEmpty {
                            Text(verbatim: password).textSelection(.enabled)
                        } else {
                            secret(row.account?.passwordReference, in: row)
                        }
                    }.width(150)
                    TableColumn("2FA 密钥") { secret($0.account?.twoFactorReference, in: $0) }.width(150)
                    TableColumn(batch.fillExisting ? L10n.text("环境编号") : L10n.text("代理类型")) { row in
                        if batch.fillExisting { Text(row.original.flatMap { model.profileNumbers[$0.id] }.map(String.init) ?? "—") }
                        else if let proxy = row.profile?.privateProxy { Text(DisplayText.proxyKind(proxy.kind)) }
                        else if row.profile?.proxyID != nil { Text("已保存代理") }
                        else { Text(row.profile == nil ? "—" : L10n.text("直连")) }
                    }
                    TableColumn("状态") { row in
                        if let error = row.error { Text(error).foregroundStyle(.red).help(error) }
                        else if row.profile == nil { Text("无需补全").foregroundStyle(.secondary) }
                        else if batch.fillExisting { Text("待补全") }
                        else { Text("待创建") }
                    }
                }.frame(minHeight: 180, idealHeight: min(360, CGFloat(batch.importRows.count) * 26 + 32))
            }
        } header: { Text("批量导入") } footer: {
            if batch.fillExisting {
                Text("没有平台账号的环境需提供唯一匹配的环境名称。请核对环境编号，确认后再补全。")
            } else {
                    Text("可导入 XLSX 或粘贴带表头的表格。每行创建一个环境，平台（platform）填域名，账号（username）填登录名。密码保存到环境资料，2FA 密钥保存在本机凭据文件。")
            }
        }
    }

    private func secret(_ reference: UUID?, in row: ProfileImportRow) -> Text {
        guard let reference, row.error == nil else { return Text(verbatim: "—") }
        guard let value = row.accountSecrets[reference] else { return Text("保留") }
        return Text(verbatim: value)
    }

    private func read(_ source: BulkProfileCreation.TableSource) {
        templateError = nil
        Task { await batch.read(source, proxies: model.proxies, profiles: model.profiles, groups: model.organization.groups) }
    }

    private func selectFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "xlsx")!]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { read(.workbook(url)) }
    }

    private func downloadTemplate() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "xlsx")!]
        panel.nameFieldStringValue = L10n.text("环境导入模板.xlsx")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try ProfileExportTarget.writeWorkbook([ProfileImportTable.headers], sheetName: "user_list", textColumns: true, to: url)
            templateError = nil
        } catch { templateError = DisplayText.describe(error) }
    }
}
