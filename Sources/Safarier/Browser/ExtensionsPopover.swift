import AppKit
import SwiftUI
import SafarierCore
import SafarierWebKit

extension SafarierExtensionRecord {
    var toolbarID: NSToolbarItem.Identifier { .init("extension." + packageID.uuidString) }
}

/// 同一会话的窗口共享列表。版本替换或删除时立即移除旧包，开关仍在下次启动时生效。
@MainActor
final class BrowserExtensions: ObservableObject {
    private let runtime: (any WebExtensionRuntimeProtocol)?
    private var packagesObserver: NSObjectProtocol?
    private var icons: [UUID: NSImage] = [:]
    // 工具栏直接展示的 AppKit 弹窗不会随 WebKit 上下文自动关闭。窗口仍负责持有它。
    private let popups = NSMapTable<NSUUID, NSPopover>.strongToWeakObjects()
    @Published private(set) var records: [SafarierExtensionRecord]
    let unavailableReason: String?
    @Published private(set) var states: [UUID: WebExtensionLoadState]
    @Published private(set) var isBusy = false
    @Published private(set) var message: String?

    init(runtime: (any WebExtensionRuntimeProtocol)?, runtimeDetail: String? = nil, workspace: SafarierWorkspace? = nil) {
        self.runtime = runtime
        records = runtime?.records ?? []
        states = runtime?.states ?? [:]
        unavailableReason = runtime == nil ? runtimeDetail ?? L10n.text("当前环境无法运行扩展。") : nil
        if let workspace, !records.isEmpty {
            packagesObserver = DistributedNotificationCenter.default().addObserver(
                forName: SafarierWorkspace.extensionPackagesDidChange,
                object: ProfilesSyncNotification.workspaceScope(for: workspace.root), queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
            refresh()
        }
    }

    deinit {
        if let packagesObserver { DistributedNotificationCenter.default().removeObserver(packagesObserver) }
    }

    func toolbarIcon(for record: SafarierExtensionRecord, in workspace: SafarierWorkspace) -> NSImage? {
        if let image = icons[record.packageID] { return image }
        guard let url = try? workspace.extensionManifest(for: record).iconURL, let image = NSImage(contentsOf: url) else { return nil }
        image.size = NSSize(width: 18, height: 18)
        icons[record.packageID] = image
        return image
    }

    func refresh() {
        guard let runtime else { return }
        let previous = records
        do {
            try runtime.refreshPackages()
            records = runtime.records
            states = runtime.states
            message = nil
        } catch {
            records = []
            states = [:]
            message = L10n.text("无法读取扩展元数据。")
        }
        for record in previous where !records.contains(record) {
            icons[record.packageID] = nil
            let key = record.packageID as NSUUID
            popups.object(forKey: key)?.close()
            popups.removeObject(forKey: key)
        }
    }

    func waitUntilSettled() async {
        guard let runtime else { return }
        await runtime.waitUntilSettled()
        states = runtime.states
    }

    func retry(_ id: UUID) async {
        guard let runtime, !isBusy else { return }
        // 列表打开后，另一个窗口可能已重试成功，管理器也可能已替换安装包。
        refresh()
        guard case .failed = states[id], let record = records.first(where: { $0.id == id }) else { return }
        isBusy = true
        defer { isBusy = false }
        states[id] = .pending
        await runtime.load(record)
        refresh()
        if case .failed(let reason) = states[id] {
            message = L10n.text("未能加载“%@”。", record.name) + " " + reason
        }
    }

    func status(for record: SafarierExtensionRecord) -> String {
        switch states[record.id] {
        case .pending: return L10n.text("正在加载…")
        case .loaded: return runtime?.hasPopup(for: record.id) == true ? L10n.text("已加载") : L10n.text("已加载 · 无弹窗")
        case .failed(let reason): return L10n.text("扩展出错：%@", reason)
        case nil: return L10n.text("未加载")
        }
    }

    /// WebKit 取弹窗时就可能创建其视图，只能在用户点选扩展后取一次。
    func popup(for record: SafarierExtensionRecord) -> NSPopover? {
        refresh()
        guard let runtime, records.contains(record) else { return nil }
        guard states[record.id] == .loaded else {
            message = status(for: record)
            return nil
        }
        guard runtime.hasPopup(for: record.id) else {
            message = L10n.text("“%@”没有提供弹窗。", record.name)
            return nil
        }
        guard let popup = runtime.popup(for: record.id) else {
            message = L10n.text("无法打开“%@”的扩展弹窗。", record.name)
            return nil
        }
        popups.setObject(popup, forKey: record.packageID as NSUUID)
        message = nil
        return popup
    }
}

struct ExtensionsPopover: View {
    @ObservedObject var model: BrowserExtensions
    let profileName: String
    let openManager: () -> Void
    let open: (SafarierExtensionRecord) -> Void
    private let rowHeight: CGFloat = 54

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("扩展").font(.headline)
                    Text(L10n.text("当前环境：%@", profileName)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                if model.isBusy { ProgressView().controlSize(.small) }
                Button("打开环境管理器", action: openManager)
            }.padding(14)
            Divider()
            if !model.records.isEmpty {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(model.records) { record in
                            row(record).frame(height: rowHeight)
                        }
                    }
                }
                .frame(height: rowHeight * CGFloat(min(model.records.count, 6)))
                .scrollBounceBehavior(.basedOnSize)
            } else {
                VStack(spacing: 6) {
                    Image(systemName: "puzzlepiece.extension").font(.title)
                    if let reason = model.unavailableReason {
                        Text(verbatim: reason)
                    } else {
                        Text("当前环境没有可用的扩展。")
                    }
                }
                .foregroundStyle(.secondary).multilineTextAlignment(.center)
                .frame(maxWidth: .infinity).padding(20)
            }
            if let message = model.message {
                Label(message, systemImage: "exclamationmark.circle").font(.callout).foregroundStyle(.red)
                    .lineLimit(4).fixedSize(horizontal: false, vertical: true).padding(14).help(message)
            }
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                if !model.records.isEmpty {
                    Text("所有网页都显示已启用的扩展图标。扩展只能在获准的网站上运行脚本。")
                }
                Text("请在管理器的「扩展管理」中调整开关。更新后请重启环境以使用新版。")
            }.font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(14)
        }
        .frame(width: 352).fixedSize()
        .task { await model.waitUntilSettled() }
    }

    private func row(_ record: SafarierExtensionRecord) -> some View {
        let state = model.states[record.id]
        let loaded = state == .loaded
        let status = model.status(for: record)
        return HStack(spacing: 10) {
            Button { open(record) } label: {
                HStack(spacing: 10) {
                    if case .failed = state {
                        Image(systemName: "exclamationmark.triangle.fill").font(.title3).foregroundStyle(.orange)
                    } else {
                        Image(systemName: "puzzlepiece.extension.fill").font(.title3)
                            .foregroundStyle(loaded ? Color.accentColor : Color.secondary)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: record.name).fontWeight(.medium).lineLimit(1)
                        HStack(spacing: 6) {
                            Text(verbatim: record.version)
                            Text(verbatim: status)
                        }.font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain).disabled(!loaded || model.isBusy)
            .help(Text(verbatim: "\(record.name) · \(status)"))
            if case .failed = state {
                Button("重试") { Task { await model.retry(record.id) } }
                    .controlSize(.small).disabled(model.isBusy)
            }
        }.padding(.horizontal, 14)
    }
}
