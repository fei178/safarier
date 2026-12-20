import AppKit
import SwiftUI
import UniformTypeIdentifiers
import SafarierCore
import SafarierWebKit

struct ExtensionManagementView: View {
    @ObservedObject var model: ManagerModel
    @State private var search = ""
    @State private var targeted = false
    @FocusState private var searchFocused: Bool

    private var results: [SafarierExtensionRecord] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return model.extensions.reversed().filter {
            query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) || $0.version.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    Text("扩展管理").font(.title2.bold())
                    Text(L10n.text("%lld / %lld 已启用", model.extensions.filter(\.isEnabled).count, model.extensions.count))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if model.processingExtension { ProgressView().controlSize(.small) }
                    Button { chooseSource() } label: { Label("添加扩展…", systemImage: "plus") }
                        .buttonStyle(.borderedProminent).disabled(model.processingExtension)
                }
                HStack {
                    Button { searchFocused = true } label: { Image(systemName: "magnifyingglass") }
                        .buttonStyle(.plain).foregroundStyle(.secondary).keyboardShortcut("f", modifiers: .command)
                        .accessibilityLabel("搜索扩展")
                    TextField("搜索扩展名称或版本", text: $search).textFieldStyle(.plain).focused($searchFocused)
                    if !search.isEmpty {
                        Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).help("清除搜索")
                    }
                }
                .padding(.horizontal, 9).frame(height: 30)
                .background(.background, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary))
                if WebExtensionSupport.isRuntimeAvailable {
                    Text("开关适用于所有现有及新建环境，扩展数据按环境隔离。正在运行的环境重启后生效。")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    Label("原生扩展需要 macOS 15.4 或更高版本。", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                }
            }.padding(20)
            Divider()
            let records = results
            // 同一扩展升级后换一行，避免沿用旧包的图标、简介和权限弹窗。
            List(records, id: \.packageID) { record in
                ExtensionRow(model: model, record: record, update: { chooseSource(replacing: record) })
                    .disabled(model.processingExtension)
            }
            .overlay {
                if model.extensions.isEmpty {
                    ContentUnavailableView {
                        Label("当前没有已安装扩展。", systemImage: "puzzlepiece.extension")
                    } description: {
                        Text("拖入 ZIP、扩展目录或 .appex 包，或点击「添加扩展」。安装包只保存在本机。")
                    }
                } else if records.isEmpty {
                    ContentUnavailableView.search(text: search)
                }
            }
        }
        .overlay {
            if targeted {
                RoundedRectangle(cornerRadius: 8).strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6]))
                    .padding(6).allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard !model.processingExtension, urls.count == 1, let url = urls.first, url.isFileURL else { return false }
            Task { await model.prepareExtension(from: url) }
            return true
        } isTargeted: { targeted = $0 }
        .onAppear { model.reloadExtensions() }
    }

    static func importPanel() -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = false
        panel.allowedContentTypes = [.zip, .folder, .applicationExtension]
        panel.message = L10n.text("选择含 manifest.json 的 ZIP 压缩包、扩展目录或 .appex 扩展包")
        return panel
    }

    private func chooseSource(replacing record: SafarierExtensionRecord? = nil) {
        let panel = Self.importPanel()
        panel.title = record == nil ? L10n.text("添加扩展") : L10n.text("更新扩展")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await model.prepareExtension(from: url, replacing: record) }
    }
}

private struct ExtensionRow: View {
    @ObservedObject var model: ManagerModel
    let record: SafarierExtensionRecord
    let update: () -> Void
    @State private var manifest: ExtensionManifest?
    @State private var readError: String?
    @State private var showingPermissions = false

    var body: some View {
        HStack(spacing: 14) {
            ExtensionIcon(url: manifest?.iconURL)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(verbatim: manifest?.name ?? record.name).fontWeight(.semibold).lineLimit(1)
                    Text(verbatim: "v\(record.version)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                if let readError {
                    Text(verbatim: readError).foregroundStyle(.red).lineLimit(2).help(readError)
                } else if let manifest, !manifest.summary.isEmpty {
                    Text(verbatim: manifest.summary).font(.callout).foregroundStyle(.secondary).lineLimit(2).help(manifest.summary)
                }
                if record.needsGlobalConfirmation {
                    Text("此扩展曾按环境启用。要在所有环境使用，请重新开启。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            Button("查看权限") { showingPermissions = true }
                .disabled(manifest == nil)
                .popover(isPresented: $showingPermissions) {
                    if let manifest { ExtensionPermissions(manifest: manifest).padding(16).frame(width: 340) }
                }
            Button("更新…", action: update)
            Toggle(isOn: Binding(get: { record.isEnabled }, set: { model.setExtensionEnabled($0, for: record) })) {
                Text(L10n.text("在所有环境启用「%@」", record.name))
            }
            .toggleStyle(.switch).labelsHidden()
            .disabled(!record.isEnabled && (manifest == nil || !WebExtensionSupport.isRuntimeAvailable))
            Button(role: .destructive) { model.confirmation = .deleteExtension(record) } label: {
                Image(systemName: "trash")
            }.help("删除扩展").accessibilityLabel("删除扩展")
        }
        .buttonStyle(.borderless).padding(.vertical, 10)
        .task {
            do {
                let value = try await Task.detached(priority: .userInitiated) { [workspace = model.workspace] in
                    try workspace.extensionManifest(for: record)
                }.value
                if !Task.isCancelled { manifest = value }
            } catch {
                if !Task.isCancelled { readError = DisplayText.describe(error) }
            }
        }
    }
}

struct ExtensionInstallView: View {
    @ObservedObject var model: ManagerModel
    let package: ExtensionPackage

    var body: some View {
        let manifest = package.manifest
        VStack(alignment: .leading, spacing: 16) {
            Text(package.replacing == nil ? L10n.text("添加扩展") : L10n.text("更新扩展")).font(.title2.bold())
            HStack(spacing: 12) {
                ExtensionIcon(url: manifest.iconURL)
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: manifest.name).font(.headline).lineLimit(2)
                    if let original = package.replacing {
                        Text(verbatim: "v\(original.version) → v\(manifest.version)")
                    } else {
                        Text(verbatim: "v\(manifest.version)")
                    }
                }
            }
            if !manifest.summary.isEmpty { Text(verbatim: manifest.summary).lineLimit(3) }
            Divider()
            ExtensionPermissions(manifest: manifest, previous: package.previousManifest)
            if package.replacing == nil {
                Text("安装包只保存在本机，添加后默认关闭。开启后，扩展可在所有环境的获准网站运行脚本。")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                Text("更新后立即卸载并删除旧包，不保留备份。全局开关和各环境的扩展数据会保留。请重启正在运行的环境以加载新版。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("取消") { model.sheet = nil }.keyboardShortcut(.cancelAction)
                Button(package.replacing == nil ? L10n.text("添加") : L10n.text("确认更新")) {
                    Task { await model.installExtension(package) }
                }.keyboardShortcut(.defaultAction)
            }
        }.padding(22).frame(width: 460)
    }
}

private struct ExtensionPermissions: View {
    let manifest: ExtensionManifest
    var previous: ExtensionManifest?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if let previous {
                    let added = manifest.permissions.filter { !previous.permissions.contains($0) }
                        + manifest.sites.filter { !previous.sites.contains($0) }
                    if added.isEmpty {
                        Text("未新增权限或网站。").foregroundStyle(.secondary)
                    } else {
                        Label("新增权限或网站", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                        Text(verbatim: added.joined(separator: "\n"))
                    }
                }
                Text("声明的权限").font(.headline)
                Text(verbatim: manifest.permissions.isEmpty ? "—" : manifest.permissions.joined(separator: ", "))
                Text("工具栏图标：所有网页").font(.headline)
                Text("扩展声明的网站访问范围").font(.headline)
                Text(verbatim: manifest.sites.isEmpty ? "—" : manifest.sites.joined(separator: "\n"))
            }
            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        }.scrollBounceBehavior(.basedOnSize).frame(height: previous == nil ? 158 : 218)
    }
}

private struct ExtensionIcon: View {
    let url: URL?
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().scaledToFit()
            } else {
                Image(systemName: "puzzlepiece.extension.fill").font(.title2).foregroundStyle(Color.accentColor)
                    .frame(width: 42, height: 42).background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 9))
            }
        }
        .frame(width: 42, height: 42)
        .task(id: url) { image = url.flatMap { NSImage(contentsOf: $0) } }
    }
}
