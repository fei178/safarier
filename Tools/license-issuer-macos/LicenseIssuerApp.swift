import AppKit
import SwiftUI
import UniformTypeIdentifiers

@main
private struct SafarierLicenseIssuerApp: App {
    var body: some Scene {
        WindowGroup {
            LicenseIssuerView()
                .frame(minWidth: 680, minHeight: 610)
        }
    }
}

private struct LicenseIssuerView: View {
    @State private var requestCode = ""
    @State private var licenseCode = ""
    @State private var keyURL = LicenseIssuer.defaultKeyURL
    @State private var statusMessage = ""
    @State private var errorMessage = ""
    @State private var isShowingError = false

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .center, spacing: 14) {
                Image(systemName: "key.horizontal.fill")
                    .font(.system(size: 30, weight: .medium))
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Safarier 授权码生成器")
                        .font(.title2.weight(.semibold))
                    Text("输入用户发来的设备认证串，生成绑定到该电脑的授权码。")
                        .foregroundStyle(.secondary)
                }
            }

            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Label("设备认证串", systemImage: "desktopcomputer")
                            .font(.headline)
                        Spacer()
                        Button("粘贴") {
                            requestCode = NSPasteboard.general.string(forType: .string) ?? requestCode
                        }
                    }
                    TextEditor(text: $requestCode)
                        .font(.system(.body, design: .monospaced))
                        .frame(minHeight: 100)
                        .accessibilityLabel("设备认证串")
                }
                .padding(4)
            }

            HStack(spacing: 12) {
                Button {
                    generateLicense()
                } label: {
                    Label("生成授权码", systemImage: "checkmark.seal")
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)

                Button("清空") {
                    requestCode = ""
                    licenseCode = ""
                    statusMessage = ""
                }

                if !statusMessage.isEmpty {
                    Label(statusMessage, systemImage: "checkmark.circle.fill")
                        .font(.callout)
                        .foregroundStyle(.green)
                }
                Spacer()
            }

            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Label("生成的授权码", systemImage: "ticket")
                            .font(.headline)
                        Spacer()
                        Button("复制授权码") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(licenseCode, forType: .string)
                            statusMessage = "授权码已复制"
                        }
                        .disabled(licenseCode.isEmpty)
                    }
                    TextEditor(text: .constant(licenseCode))
                        .font(.system(.body, design: .monospaced))
                        .frame(minHeight: 110)
                        .accessibilityLabel("生成的授权码")
                }
                .padding(4)
            }

            Divider()

            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("签发密钥")
                        .font(.subheadline.weight(.medium))
                    Text(keyURL.path)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
                Spacer(minLength: 12)
                Button("选择密钥…", action: chooseKeyFile)
            }

            Text("仅在授权管理员的电脑上保管签发密钥。请勿将密钥文件发给 Safarier 用户。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(26)
        .alert("无法生成授权码", isPresented: $isShowingError) {
            Button("好", role: .cancel) {}
        } message: {
            Text(errorMessage)
        }
    }

    private func generateLicense() {
        do {
            licenseCode = try LicenseIssuer.issueLicense(for: requestCode, keyURL: keyURL)
            statusMessage = "授权码已生成"
        } catch {
            licenseCode = ""
            statusMessage = ""
            errorMessage = error.localizedDescription
            isShowingError = true
        }
    }

    private func chooseKeyFile() {
        let panel = NSOpenPanel()
        panel.title = "选择 Safarier 签发密钥"
        panel.message = "请选择仅由授权管理员保管的 .safarier-license-issuer.key 文件。"
        panel.directoryURL = keyURL.deletingLastPathComponent()
        panel.nameFieldStringValue = keyURL.lastPathComponent
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.data]

        if panel.runModal() == .OK, let selectedURL = panel.url {
            keyURL = selectedURL
            statusMessage = "已选择签发密钥"
        }
    }
}
