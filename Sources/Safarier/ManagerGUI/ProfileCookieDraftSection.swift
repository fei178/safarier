import SafarierCore
import SwiftUI

struct ProfileCookieDraftSection: View {
    @ObservedObject var editor: ProfileEditorState
    @ObservedObject var model: ManagerModel
    @State private var loadError: String?
    @State private var reloadNumber = 0
    @State private var editValue: ProfileCookie?
    @State private var showManualEntry = false
    @State private var preview: CookieDraftPreview?
    @State private var fileError: String?
    @FocusState private var focusedField: ProfileEditorField?

    private var available: Bool {
        guard let profile = editor.original else { return true }
        return model.runState(profile.id) == .stopped && !model.purging.contains(profile.id)
    }

    var body: some View {
        let text = editor.values.cookieText
        let domain = editor.values.cookieDomain
        ProfileFormSection {
            if !available {
                Text("请先停止环境，再管理 Cookie。").foregroundStyle(.secondary)
            } else if editor.original != nil && editor.cookieDraft == nil {
                if let loadError {
                    Text(loadError).foregroundStyle(.red)
                    Button("重新读取 Cookie") { reloadNumber += 1 }
                } else {
                    ProgressView().controlSize(.small)
                }
            } else {
                cookieRows
                importFields(text: text)
            }
        } header: {
            Text("Cookie 管理")
        } footer: {
            if editor.original == nil {
                Text("新环境首次启动时写入 Cookie。支持 AdsPower Cookie JSON、Netscape cookies.txt 和 Name=Value；Name=Value 格式需要填写目标域名。")
            } else if editor.values.mode == .ephemeral {
                Text("保存后在下次启动时导入，临时环境关闭后清除会话数据。")
            } else {
                Text("保存后应用修改。同一名称、域名和路径的待导入值优先；删除时同时移除两处。")
            }
        }
        .task(id: CookieLoadRequest(profileID: editor.original?.id, available: available,
                                    hasDraft: editor.cookieDraft != nil, reload: reloadNumber)) {
            guard let profile = editor.original, available, editor.cookieDraft == nil else { return }
            loadError = nil
            do {
                let snapshot = try await model.loadCookies(for: profile)
                guard !Task.isCancelled, editor.original?.id == profile.id, editor.cookieDraft == nil else { return }
                editor.cookieDraft = ProfileCookieDraft(snapshot)
            } catch {
                if !Task.isCancelled { loadError = error.localizedDescription }
            }
        }
        .sheet(item: $editValue) { entry in
            CookieEntrySheet(original: entry) { updated in
                var draft = editor.cookieDraft ?? ProfileCookieDraft()
                draft.entries[entry.id] = nil
                draft.entries[updated.id] = updated
                editor.cookieDraft = draft
            }
        }
        .sheet(isPresented: $showManualEntry) {
            CookieEntrySheet(original: nil) { entry in
                var draft = editor.cookieDraft ?? ProfileCookieDraft()
                draft.entries[entry.id] = entry
                editor.cookieDraft = draft
            }
        }
        .onChange(of: [text, domain]) {
            fileError = nil
            if editor.errorField == .cookieText || editor.errorField == .cookieDomain {
                editor.errorText = nil
            }
        }
        .onChange(of: editor.errorText, initial: true) {
            if editor.errorText != nil, editor.errorField == .cookieText || editor.errorField == .cookieDomain {
                focusedField = editor.errorField
            }
        }
        .task(id: [text, domain]) {
            preview = nil
            guard !text.isEmpty else { return }
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            let result = await CookieDraftPreview.read(text: text, domain: domain)
            guard !Task.isCancelled else { return }
            preview = result
        }
    }

    @ViewBuilder private var cookieRows: some View {
        if let draft = editor.cookieDraft, !draft.entries.isEmpty {
            let rows = draft.entries.values.sorted {
                ($0.id.domain, $0.id.path, $0.id.name) < ($1.id.domain, $1.id.path, $1.id.name)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(rows) { entry in
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: entry.id.name).lineLimit(1)
                                Text(verbatim: entry.id.domain + entry.id.path).lineLimit(1)
                                    .foregroundStyle(.secondary).font(.caption)
                            }
                            Spacer(minLength: 4)
                            Text(source(for: entry.id, in: draft)).font(.caption).foregroundStyle(.secondary)
                            Button("修改") { editValue = entry }.buttonStyle(.borderless)
                            Button("删除", role: .destructive) { editor.cookieDraft?.entries[entry.id] = nil }
                                .buttonStyle(.borderless)
                        }
                    }
                }
            }
            .frame(height: min(CGFloat(rows.count) * 39, 192))
        }
        HStack {
            Button("添加 Cookie…") { showManualEntry = true }
            if editor.original != nil {
                Button("重新读取 Cookie") {
                    editor.cookieDraft = nil
                    editor.values.cookieText = ""
                    editor.values.cookieDomain = ""
                    editor.errorText = nil
                    reloadNumber += 1
                }
                .help("放弃 Cookie 草稿并重新读取，其余环境设置保留。")
            }
        }
    }

    private func source(for id: ProfileCookie.ID, in draft: ProfileCookieDraft) -> String {
        if draft.baseline.pending[id] != nil {
            return draft.baseline.stored[id] == nil ? L10n.text("待导入") : L10n.text("已存储和待导入")
        }
        if draft.baseline.stored[id] != nil { return L10n.text("已存储") }
        return L10n.text("新增")
    }

    @ViewBuilder private func importFields(text: String) -> some View {
        TextField("Cookie 内容", text: $editor.values.cookieText,
                  prompt: Text("粘贴 Cookie JSON、Netscape cookies.txt 或 Name=Value"), axis: .vertical)
            .lineLimit(4...9)
            .font(.system(.body, design: .monospaced))
            .focused($focusedField, equals: .cookieText)
            .id(ProfileEditorField.cookieText)
        if CookieImportParser.requiresDomain(text) {
            TextField("目标域名", text: $editor.values.cookieDomain, prompt: Text("例如 .example.com"))
                .autocorrectionDisabled()
                .focused($focusedField, equals: .cookieDomain)
                .id(ProfileEditorField.cookieDomain)
        }
        HStack {
            CookieFileButton(text: $editor.values.cookieText, errorText: $fileError)
            Button("合并到草稿") {
                do {
                    let result = try CookieImportParser.parse(text, defaultDomain: editor.values.cookieDomain)
                    var draft = editor.cookieDraft ?? ProfileCookieDraft()
                    draft.merge(result.cookies)
                    editor.cookieDraft = draft
                    editor.values.cookieText = ""
                    editor.values.cookieDomain = ""
                } catch {
                    fileError = error.localizedDescription
                }
            }
            .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if let fileError {
                Text(fileError).foregroundStyle(.red)
            } else if let preview {
                switch preview {
                case .parsed(let format, let count, let skipped):
                    Text(L10n.text("%@ · 有效 %lld 条，跳过 %lld 条", format, count, skipped))
                        .foregroundStyle(.secondary)
                case .failed(let message):
                    Text(message).foregroundStyle(.red)
                }
            }
        }
        .font(.callout)
    }
}

private struct CookieLoadRequest: Equatable {
    let profileID: UUID?
    let available: Bool
    let hasDraft: Bool
    let reload: Int
}

enum CookieDraftPreview: Equatable, Sendable {
    case parsed(format: String, count: Int, skipped: Int)
    case failed(String)

    static func read(text: String, domain: String) async -> Self? {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        do {
            let result = try CookieImportParser.parse(text, defaultDomain: domain)
            let format: String
            switch result.format {
            case .json: format = "JSON"
            case .netscape: format = "Netscape"
            case .nameValue: format = "Name=Value"
            }
            return .parsed(format: format, count: result.cookies.count, skipped: result.skippedCount)
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}

private struct CookieEntrySheet: View {
    let original: ProfileCookie?
    let onSave: (ProfileCookie) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var domain: String
    @State private var path: String
    @State private var value: String
    @State private var secure: Bool
    @State private var httpOnly: Bool
    @State private var showValue = false
    @State private var error: String?

    init(original: ProfileCookie?, onSave: @escaping (ProfileCookie) -> Void) {
        self.original = original
        self.onSave = onSave
        _name = State(initialValue: original?.id.name ?? "")
        _domain = State(initialValue: original?.cookie.domain ?? "")
        _path = State(initialValue: original?.id.path ?? "/")
        _value = State(initialValue: original?.cookie.value ?? "")
        _secure = State(initialValue: original?.cookie.isSecure ?? false)
        _httpOnly = State(initialValue: original?.cookie.isHTTPOnly ?? false)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(original == nil ? L10n.text("添加 Cookie") : L10n.text("修改 Cookie")).font(.headline)
            ProfileFormRow("名称") { TextField("名称", text: $name).labelsHidden().disabled(original != nil) }
            ProfileFormRow("域名") { TextField("域名", text: $domain).labelsHidden().disabled(original != nil) }
            ProfileFormRow("路径") { TextField("路径", text: $path).labelsHidden().disabled(original != nil) }
            ProfileFormRow("值") {
                HStack {
                    if showValue { TextField("值", text: $value).labelsHidden() }
                    else { SecureField("值", text: $value).labelsHidden() }
                    Button { showValue.toggle() } label: { Image(systemName: showValue ? "eye.slash" : "eye") }
                        .buttonStyle(.borderless).accessibilityLabel("显示或隐藏值")
                }
            }
            HStack {
                Toggle("Secure", isOn: $secure)
                Toggle("HttpOnly", isOn: $httpOnly)
            }
                .disabled(original != nil)
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("取消", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("应用到草稿") {
                    do {
                        let entry: ProfileCookie
                        if let original {
                            entry = try original.replacingValue(value)
                        } else {
                            let host = domain.trimmingCharacters(in: .whitespacesAndNewlines)
                            let key = name.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !key.isEmpty, !key.contains(where: { $0.isWhitespace || ";=".contains($0) }),
                                  !host.isEmpty, !host.contains(where: \.isWhitespace), URLComponents(string: "http://" + host)?.host == host,
                                  path.hasPrefix("/") else { throw ProfileCookieError.invalid }
                            var properties: [HTTPCookiePropertyKey: Any] = [.name: key, .domain: host, .path: path, .value: value]
                            if secure { properties[.secure] = "TRUE" }
                            if httpOnly { properties[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
                            guard let cookie = HTTPCookie(properties: properties) else { throw ProfileCookieError.invalid }
                            entry = ProfileCookie(cookie: cookie)
                        }
                        onSave(entry)
                        dismiss()
                    } catch { self.error = error.localizedDescription }
                }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
            }
        }.padding(20).frame(width: 440)
    }
}
