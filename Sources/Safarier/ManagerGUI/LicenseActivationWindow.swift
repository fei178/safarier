import AppKit
import SafarierCore
import SwiftUI

@MainActor
enum LicenseActivationWindow {
    static func present(license: MachineLicense) -> Bool {
        let requestCode: String
        do {
            requestCode = try license.deviceRequestCode()
        } catch {
            showError(L10n.text("无法读取本机授权信息：%@", String(describing: error)))
            return false
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        app.activate(ignoringOtherApps: true)
        var enteredCode = ""

        while let code = prompt(requestCode: requestCode, enteredCode: enteredCode) {
            enteredCode = code
            do {
                try license.activate(with: enteredCode)
                return true
            } catch MachineLicenseError.invalidLicense {
                showError(L10n.text("授权码无效或不属于这台电脑。"))
            } catch {
                showError(L10n.text("授权码验证通过，但保存到本机钥匙串失败：%@", String(describing: error)))
            }
        }
        return false
    }

    private static func prompt(requestCode: String, enteredCode: String) -> String? {
        let panel = ActivationPanel(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        panel.title = L10n.applicationName
        panel.isReleasedWhenClosed = false
        var submittedCode: String?
        let form = ActivationForm(requestCode: requestCode, enteredCode: enteredCode) { code in
            submittedCode = code
            NSApp.stopModal()
        }
        let content = NSHostingView(rootView: form)
        panel.contentView = content
        panel.setContentSize(content.fittingSize)
        panel.center()
        panel.makeKeyAndOrderFront(nil)
        NSApp.runModal(for: panel)
        panel.orderOut(nil)
        return submittedCode
    }

    static func showError(_ message: String) {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        app.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = L10n.text("无法完成授权")
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: L10n.text("好"))
        alert.runModal()
    }
}

@MainActor
private final class ActivationPanel: NSPanel {
    override func close() {
        if NSApp.modalWindow === self { NSApp.stopModal() }
        super.close()
    }
}

private struct ActivationForm: View {
    let requestCode: String
    @State var enteredCode: String
    let finish: (String?) -> Void
    @FocusState private var editingCode: Bool

    init(requestCode: String, enteredCode: String, finish: @escaping (String?) -> Void) {
        self.requestCode = requestCode
        _enteredCode = State(initialValue: enteredCode)
        self.finish = finish
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 48, height: 48)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 5) {
                    Text("起源浏览器尚未授权").font(.title2.bold())
                    Text("请把本机认证串发给授权管理员，取得授权码后粘贴到下方。授权成功后会保存在这台电脑上。")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("本机认证串").font(.headline)
                    Spacer()
                    Button("复制认证串") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(requestCode, forType: .string)
                    }
                }
                Text(verbatim: requestCode)
                    .font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("授权码").font(.headline)
                    Spacer()
                    Button("粘贴") {
                        if let code = NSPasteboard.general.string(forType: .string) {
                            enteredCode = code
                            editingCode = true
                        }
                    }
                }
                TextField("粘贴授权码", text: $enteredCode)
                    .textFieldStyle(.roundedBorder)
                    .focused($editingCode)
            }

            HStack {
                Spacer()
                Button("退出") { finish(nil) }
                    .keyboardShortcut(.cancelAction)
                Button("激活起源浏览器") { finish(enteredCode) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(enteredCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(24)
        .frame(width: 580, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { editingCode = true }
    }
}
