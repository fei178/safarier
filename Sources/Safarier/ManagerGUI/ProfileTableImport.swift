import Foundation
import SafarierCore

struct ProfileImportRow: Identifiable {
    let number: Int
    var id: Int { number }
    var name: String
    var group = ""
    var profile: Profile?
    var original: Profile?
    var account: ProfilePlatformAccount?
    var accountSecrets: [UUID: String] = [:]
    var proxyPassword: String?
    var skipped: [String] = []
    var error: String?
}

enum ProfileImportTable {
    static let headers = ["acc_id", "id", "group", "name", "remark", "platform", "username", "password", "fakey",
                          "cookie", "proxytype", "ipchecker", "proxy", "proxyurl", "proxyid", "ip", "countrycode", "ua"]
    private static let aliases = [
        "名称": "name", "环境名称": "name", "分组": "group", "备注": "remark",
        "平台": "platform", "账号平台": "platform", "账户平台": "platform", "平台域名": "platform",
        "账号": "username", "账户": "username", "用户账号": "username", "用户名": "username", "account": "username",
        "密码": "password", "用户密码": "password", "平台密码": "password", "2fa": "fakey", "2fa 密钥": "fakey",
        "代理类型": "proxytype", "代理地址": "proxy", "代理": "proxy", "ip 查询渠道": "ipchecker"
    ]

    static func prepare(_ lines: [ProfileImportLine], proxies: [ProxySettings], existing: [Profile]? = nil,
                        groups: [ProfileGroup] = []) throws -> [ProfileImportRow] {
        guard let first = lines.first else { throw ProfileImportError.format }
        let trim = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{feff}"))
        let columns = first.cells.map { cell in
            let key = cell.trimmingCharacters(in: trim).lowercased()
            return aliases[key] ?? key
        }
        let namedColumns = columns.filter { !$0.isEmpty }
        guard Set(namedColumns).count == namedColumns.count, Set(namedColumns).isSubset(of: headers),
              columns.contains("name") || (columns.contains("platform") && columns.contains("username")) else {
            throw ProfileImportError(L10n.text("表头需包含名称（name），或同时包含平台（platform）和账号（username）。请检查是否有重复或不支持的列。"))
        }
        guard lines.count > 1 else { throw ProfileImportError(L10n.text("表格中没有环境数据。")) }
        guard lines.count <= 1001 else { throw ProfileImportError.limit }

        let groupNames = Dictionary(uniqueKeysWithValues: groups.map { ($0.id, $0.name) })
        let byName = Dictionary(grouping: existing ?? [], by: \.name)
        var rows = lines.dropFirst().map { line in
            var fields: [String: String] = [:]
            for (key, value) in zip(columns, line.cells) where !key.isEmpty { fields[key] = value }
            func field(_ key: String) -> String { fields[key, default: ""].trimmingCharacters(in: .whitespacesAndNewlines) }
            let suppliedName = field("name")
            let name = existing == nil && suppliedName.isEmpty ? L10n.text("环境-%lld", line.number) : suppliedName
            var row = ProfileImportRow(number: line.number, name: name)
            row.skipped = ["acc_id", "id", "cookie", "ip", "countrycode", "ua"].filter { !field($0).isEmpty }
            do {
                guard !line.cells.enumerated().contains(where: { !$0.element.isEmpty && (!columns.indices.contains($0.offset) || columns[$0.offset].isEmpty) }) else {
                    throw ProfileImportError(L10n.text("有数据的列缺少表头。"))
                }
                let group = field("group")
                row.group = group == "未分组" || group.lowercased() == "ungrouped" ? "" : group
                guard row.group.count <= 30 else { throw OrganizationError.groupLength }
                // 密码首尾的空格也属于密码，不按普通表格字段裁剪。
                let password = unquoteImportedSecret(fields["password"] ?? "")
                let platform = field("platform"), username = field("username")
                let twoFactor = unquoteImportedSecret(field("fakey"))
                var profile = Profile(name: name, mode: .persistent, notes: field("remark"),
                                      deviceModel: existing == nil ? MacDeviceModel.randomPreset().id : nil)
                if existing != nil || !platform.isEmpty || !username.isEmpty || !password.isEmpty || !twoFactor.isEmpty {
                    let draft = ProfileAccountDraft(account: .init(platform: platform, username: username),
                                                    password: password, twoFactor: twoFactor)
                    let account = try draft.validated(original: nil)
                    row.account = account
                    if let existing {
                        // 补全时不解析原表出站：旧代理可能已更换，也不应据此改动当前环境。
                        row.skipped += ["remark", "proxytype", "ipchecker", "proxy", "proxyurl", "proxyid"].filter { !field($0).isEmpty }
                        let candidates = suppliedName.isEmpty ? existing : byName[suppliedName, default: []]
                        try supplement(&row, account: account, draft: draft, candidates: candidates,
                                       groupNames: groupNames, matchGroup: !group.isEmpty)
                        return row
                    }
                    profile.accounts = [account]
                    draft.addSecrets(to: &row.accountSecrets)
                }
                if !field("ipchecker").isEmpty {
                    guard let service = IPLookupService.allCases.first(where: { $0.rawValue.lowercased() == field("ipchecker").lowercased() }) else {
                        throw ProfileImportError(L10n.text("无法识别 ipchecker 查询渠道。"))
                    }
                    profile.ipLookupService = service
                }
                let type = field("proxytype").lowercased()
                let address = field("proxy"), reference = field("proxyid")
                guard field("proxyurl").isEmpty else { throw ProfileImportError(L10n.text("不支持动态代理刷新地址，请改用固定代理。")) }
                if !address.isEmpty {
                    let kind: ProxyKind?
                    switch type {
                    case "": kind = nil
                    case "socks5", "socks5h", "socks": kind = .socks5
                    case "http", "httpconnect": kind = .httpConnect
                    default: throw ProfileImportError(L10n.text("代理类型与地址不匹配，或协议不受支持。"))
                    }
                    // 刷新接口和带参数的网址不能按固定代理地址截断后误用。
                    guard !address.contains("://") || (URLComponents(string: address).map({
                        ($0.path.isEmpty || $0.path == "/") && $0.query == nil && $0.fragment == nil
                    }) == true) else { throw ProfileImportError(L10n.text("请检查代理协议、地址和端口。")) }
                    guard let parsed = ProxyStringParser.parse(address), kind == nil || parsed.kind == nil || parsed.kind == kind else {
                        throw ProfileImportError(L10n.text("请检查代理协议、地址和端口。"))
                    }
                    if parsed.username != nil && parsed.password?.isEmpty != false { throw ProxyManagementError.missingPassword }
                    profile.setOutbound(.privateProxy(.init(kind: parsed.kind ?? kind ?? .socks5, host: parsed.host,
                                                            port: parsed.port, username: parsed.username)))
                    row.proxyPassword = parsed.password.map(unquoteImportedSecret)
                    if !reference.isEmpty { row.skipped.append("proxyid") }
                } else if !reference.isEmpty {
                    guard let id = UUID(uuidString: reference), let proxy = proxies.first(where: { $0.id == id }),
                          type.isEmpty || type == proxy.kind.rawValue.lowercased() || (type == "http" && proxy.kind == .httpConnect) else {
                        throw ProfileImportError(L10n.text("proxyid 未匹配本机代理，请填写完整代理地址。"))
                    }
                    profile.setOutbound(.proxy(id))
                } else if !["", "direct", "noproxy", "no_proxy", "none"].contains(type) {
                    throw ProfileImportError(L10n.text("已指定代理类型，请填写代理地址。"))
                }
                profile.followProxyTimeZone = profile.hasOutboundProxy
                profile.followProxyLanguages = profile.hasOutboundProxy
                profile.spi = .defaultFeatures(hasProxy: profile.hasOutboundProxy)
                try profile.validate()
                row.profile = profile
            } catch {
                row.error = DisplayText.describe(error)
                row.accountSecrets = [:]
                row.proxyPassword = nil
            }
            return row
        }
        if existing != nil {
            // 拒绝所有冲突行，不能由表格顺序决定写入哪条密码。
            let matches = rows.indices.filter { rows[$0].original != nil }
            for indices in Dictionary(grouping: matches, by: { rows[$0].original?.id }).values where indices.count > 1 {
                for index in indices {
                    rows[index].profile = nil
                    rows[index].accountSecrets = [:]
                    rows[index].error = L10n.text("多行匹配同一环境，请只保留一行。")
                }
            }
        }
        return rows
    }

    // 一些表格工具把密码单元格的 CSV 包裹引号当成了正文；只解包完整的外层引号，
    // 保留密码内部的引号和首尾空格，避免改变真正的密码内容。
    private static func unquoteImportedSecret(_ value: String) -> String {
        guard value.first == "\"", value.last == "\"", value.count >= 2 else { return value }
        let body = value.dropFirst().dropLast()
        var result = ""
        var iterator = body.makeIterator()
        while let character = iterator.next() {
            guard character == "\"" else {
                result.append(character)
                continue
            }
            guard iterator.next() == "\"" else { return value }
            result.append("\"")
        }
        return result
    }

    private static func supplement(_ row: inout ProfileImportRow, account incoming: ProfilePlatformAccount,
                                   draft: ProfileAccountDraft, candidates: [Profile], groupNames: [UUID: String], matchGroup: Bool) throws {
        guard !incoming.username.isEmpty else { throw ProfileImportError(L10n.text("请输入账号")) }
        func group(_ profile: Profile) -> String { profile.groupID.flatMap { groupNames[$0] } ?? "" }
        let scoped = matchGroup ? candidates.filter { group($0).lowercased() == row.group.lowercased() } : candidates
        // 原表的 id / acc_id 不是本机 ID，旧版自动命名用的行号也不能作为匹配依据。
        let ambiguous = ProfileImportError(L10n.text("匹配到多个环境或账号，请核对名称和分组。"))
        var match: (Profile, Int?)?
        for profile in scoped {
            for (index, account) in profile.accounts.enumerated() where account.platform == incoming.platform && account.username == incoming.username {
                guard match == nil else { throw ambiguous }
                match = (profile, index)
            }
        }
        // 只有明确指定了唯一环境，才能给空环境或未填写账号的空白平台补资料。
        if match == nil, !row.name.isEmpty, let only = scoped.first {
            guard scoped.count == 1 else { throw ambiguous }
            if only.accounts.isEmpty {
                match = (only, nil)
            } else if only.accounts.count == 1, let slot = only.accounts.first, slot.platform == incoming.platform,
                      slot.username.isEmpty, slot.password == nil, slot.passwordReference == nil, slot.twoFactorReference == nil {
                match = (only, 0)
            }
        }
        guard let (original, index) = match else {
            throw ProfileImportError(L10n.text("未匹配到已有环境，请核对名称、分组、平台和账号。"))
        }

        row.original = original
        row.name = original.name
        row.group = group(original)
        var updated = original
        var pending = draft
        if let index {
            let current = original.accounts[index]
            pending.account = current
            pending.account.username = incoming.username
            if current.password != nil || current.passwordReference != nil { pending.password = current.password ?? "" }
            if current.twoFactorReference != nil { pending.twoFactor = "" }
            updated.accounts[index] = try pending.validated(original: current)
        } else {
            updated.accounts.append(incoming)
        }
        guard updated.accounts != original.accounts else { return }
        pending.addSecrets(to: &row.accountSecrets)
        row.profile = updated
    }
}
