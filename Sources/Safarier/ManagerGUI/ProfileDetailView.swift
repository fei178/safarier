import AppKit
import SwiftUI
import SafarierCore

struct ProfileMetadataSections: View {
    @ObservedObject var model: ManagerModel
    let profile: Profile

    var body: some View {
        ProfileFormSection {
            LabeledContent("模式") {
                VStack(alignment: .trailing, spacing: 2) {
                    Text(DisplayText.mode(profile.mode))
                    Text(DisplayText.modeDetail(profile.mode)).font(.caption).foregroundStyle(.secondary)
                }
            }
            LabeledContent("环境 ID") { Text(profile.id.uuidString).font(.caption.monospaced()).textSelection(.enabled) }
            LabeledContent("创建时间", value: profile.createdAt.formatted(date: .long, time: .shortened))
            if profile.mode == .persistent {
                LabeledContent("网站数据") {
                    fileLocation(DisplayText.webKitDataDirectory(for: profile.id), missing: "尚未创建（首次启动后生成）")
                }
            }
            LabeledContent("运行日志") {
                fileLocation(model.workspace.runnerLogURL(for: profile.id), missing: "还没有日志")
            }
        } header: { Text("沙盒") } footer: { EmptyView() }
    }

    @ViewBuilder
    private func fileLocation(_ url: URL, missing: String) -> some View {
        if FileManager.default.fileExists(atPath: url.path) {
            HStack(spacing: 6) {
                Text(url.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(url.path)
                Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: {
                    Image(systemName: "arrow.right.circle.fill")
                }
                .buttonStyle(.borderless)
                .help("在访达中显示")
            }
        } else {
            Text(L10n.text(missing)).foregroundStyle(.secondary)
        }
    }
}
