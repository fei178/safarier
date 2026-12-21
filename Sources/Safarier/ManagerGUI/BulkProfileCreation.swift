import SwiftUI
import SafarierCore

struct BulkProfileNumbering {
    var prefix = L10n.text("环境")
    var first = "1"
    var count = "1"

    var numbers: ClosedRange<Int>? {
        guard let start = Int(first), start >= 0, let count = Int(count), (1...1000).contains(count) else { return nil }
        let (last, overflow) = start.addingReportingOverflow(count - 1)
        return overflow ? nil : start...last
    }

    func name(_ number: Int) -> String {
        "\(prefix.trimmingCharacters(in: .whitespacesAndNewlines))-\(number)"
    }
}

@MainActor
final class BulkProfileCreation: ObservableObject {
    struct Failure: Identifiable {
        let profile: Profile
        let message: String
        var id: UUID { profile.id }
    }

    @Published var method = BulkProfileCreationView.Method.quick
    @Published var fillExisting = false {
        didSet { if oldValue != fillExisting { clearPreview() } }
    }
    var isFilling: Bool { method == .table && fillExisting }
    @Published private(set) var importRows: [ProfileImportRow] = []
    @Published private(set) var reading = false
    private var importGeneration = UUID()
    private var pendingRows: [ProfileImportRow] = []

    @Published var numbering = BulkProfileNumbering()
    let editor = ProfileEditorState(original: nil)
    @Published private(set) var running = false
    @Published private(set) var total = 0
    @Published private(set) var created = 0
    @Published private(set) var failures: [Failure] = []
    @Published private(set) var error: String?
    private var password: String?
    private var pendingOptions = ProfileOrganization()

    private func clearPreview() {
        importGeneration = UUID()
        importRows = []
        reading = false
        error = nil
    }

    func reset() {
        guard !running else { return }
        clearPreview()
        pendingRows = []
        numbering = BulkProfileNumbering()
        editor.values = ProfileEditorValues(original: nil)
        total = 0
        created = 0
        failures = []
        password = nil
        pendingOptions = .init()
    }

    func create(using model: ManagerModel) async {
        guard !running, total == 0 else { return }
        running = true
        error = nil
        defer { running = false }
        do {
            guard let numbers = numbering.numbers else {
                throw ProfileEditorError.field(.name, L10n.text("数量须为 1–1000，起始序号须为非负整数。"))
            }
            guard !numbering.prefix.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ProfileValidationError.emptyName
            }
            var values = editor.values
            // 以最长的名称校验 64 字限制，再为每一行生成新的环境和页签标识。
            values.name = numbering.name(numbers.upperBound)
            let hasProxy = values.outboundKind != .direct
            values.spi = ProfileEditorView.defaultSPI(for: values.mode, hasProxy: hasProxy)
            values.timeZoneSource = hasProxy ? .proxy : .system
            values.languageSource = hasProxy ? .proxy : .system
            var template = try values.profile(original: nil)
            template.setOutbound(try await model.validatedProfileOutbound(template.outbound))
            password = try model.profileProxyPassword(for: values)
            if template.privateProxy?.username != nil, password?.isEmpty != false {
                throw ProxyManagementError.missingPassword
            }
            let profiles = numbers.map { number in
                var profile = template.duplicated(name: numbering.name(number))
                profile.deviceModel = MacDeviceModel.randomPreset().id
                return profile
            }
            pendingOptions = values.selectedNewOptions
            total = profiles.count
            await insert(profiles, using: model)
        } catch {
            self.error = DisplayText.describe(error)
        }
    }

    func retry(using model: ManagerModel) async {
        if method == .table { await insertTable(using: model); return }
        guard !running, let template = failures.first?.profile else { return }
        running = true
        defer { running = false }
        let remaining = failures.map(\.profile)
        // 重试时共享代理或订阅节点可能已被移除。
        do {
            _ = try await model.validatedProfileOutbound(template.outbound)
        } catch {
            let message = DisplayText.describe(error)
            failures = remaining.map { Failure(profile: $0, message: message) }
            return
        }
        failures = []
        await insert(remaining, using: model)
    }

    enum TableSource { case workbook(URL), text(String) }

    func read(_ source: TableSource, proxies: [ProxySettings], profiles: [Profile] = [], groups: [ProfileGroup] = []) async {
        guard !running, total == 0 else { return }
        clearPreview()
        let generation = importGeneration
        let existing = fillExisting ? profiles : nil
        reading = true
        let result = await Task.detached {
            Result { () throws -> [ProfileImportRow] in
                let lines: [ProfileImportLine]
                switch source {
                case .workbook(let url): lines = try ProfileImportWorkbook.read(url)
                case .text(let text): lines = try ProfileImportWorkbook.pasted(text)
                }
                return try ProfileImportTable.prepare(lines, proxies: proxies, existing: existing, groups: groups)
            }
        }.value
        guard generation == importGeneration else { return }
        reading = false
        switch result {
        case .success(let rows): importRows = rows
        case .failure(let failure): error = (failure as? ProfileImportError ?? .format).localizedDescription
        }
    }

    func importTable(using model: ManagerModel) async {
        guard !running, !reading, total == 0 else { return }
        pendingRows = importRows.filter { $0.profile != nil }
        guard !pendingRows.isEmpty else { return }
        total = pendingRows.count
        importRows = []
        await insertTable(using: model)
    }

    private func insertTable(using model: ManagerModel) async {
        guard !running, !pendingRows.isEmpty else { return }
        running = true
        defer { running = false }
        let rows = pendingRows
        pendingRows = []
        failures = []
        var groups = Dictionary(uniqueKeysWithValues: model.organization.groups.map { ($0.name.lowercased(), $0) })
        for row in rows {
            guard var profile = row.profile else { continue }
            let key = row.group.lowercased()
            do {
                if let original = row.original {
                    guard !model.hasPendingEdits(original.id) else { throw ProfileEditorError.changedExternally }
                    try model.persistProfile(profile, isNew: false, privateProxyPassword: nil,
                                             expectedProfile: original, accountSecrets: row.accountSecrets)
                } else {
                    let existing = groups[key]
                    let newGroup = row.group.isEmpty || existing != nil ? nil : ProfileGroup(name: row.group)
                    profile.groupID = (existing ?? newGroup)?.id
                    profile.setOutbound(try await model.validatedProfileOutbound(profile.outbound))
                    try model.persistProfile(profile, isNew: true, privateProxyPassword: row.proxyPassword,
                                             creating: ProfileOrganization(groups: newGroup.map { [$0] } ?? []),
                                             accountSecrets: row.accountSecrets)
                    if let newGroup { groups[key] = newGroup }
                }
                created += 1
            } catch {
                pendingRows.append(row)
                failures.append(Failure(profile: profile, message: L10n.text("第 %lld 行：%@", row.number, DisplayText.describe(error))))
            }
            await Task.yield()
        }
        model.reload()
    }

    private func insert(_ profiles: [Profile], using model: ManagerModel) async {
        let repository = model.workspace.profiles
        // 无凭据的配置分组原子写入，避免每创建一行就重新读写整个 profiles.json。
        let chunkSize = password == nil ? 64 : 1
        for start in stride(from: 0, to: profiles.count, by: chunkSize) {
            let batch = Array(profiles[start..<min(start + chunkSize, profiles.count)])
            do {
                let additions = pendingOptions
                if let password {
                    try model.persistProfile(batch[0], isNew: true, privateProxyPassword: password, creating: additions)
                } else {
                    try await Task.detached {
                        if additions == .init() { try repository.insert(contentsOf: batch) }
                        else { try repository.saveProfiles(batch, creating: additions, credentials: model.credentialStore) }
                    }.value
                }
                pendingOptions = .init()
                created += batch.count
            } catch {
                let message = DisplayText.describe(error)
                failures.append(contentsOf: batch.map { Failure(profile: $0, message: message) })
            }
            await Task.yield()
        }
        if failures.isEmpty { password = nil }
        model.reload()
    }
}
