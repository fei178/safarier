import Foundation
import SafarierCore

struct ProfileImportRow: Identifiable {
    let number: Int
    var id: Int { number }
    let name: String
    var group = ""
    var profile: Profile?
    var proxyPassword: String?
    var skipped: [String] = []
    var error: String?
}

enum ProfileImportTable {
    static let headers = ["acc_id", "id", "group", "name", "remark", "platform", "username", "password", "fakey",
                          "cookie", "proxytype", "ipchecker", "proxy", "proxyurl", "proxyid", "ip", "countrycode", "ua"]

    static func prepare(_ lines: [ProfileImportLine], proxies: [ProxySettings]) throws -> [ProfileImportRow] {
        guard let first = lines.first else { throw ProfileImportError.format }
        let columns = first.cells.map { $0.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{feff}"))).lowercased() }
        let namedColumns = columns.filter { !$0.isEmpty }
        guard Set(namedColumns).count == namedColumns.count, Set(namedColumns).isSubset(of: headers),
              columns.contains("name") else {
            throw ProfileImportError(L10n.text("表头需包含 name，列名须与下载模板一致且不可重复。"))
        }
        guard lines.count > 1 else { throw ProfileImportError(L10n.text("表格中没有环境数据。")) }
        guard lines.count <= 1001 else { throw ProfileImportError.limit }

        return lines.dropFirst().map { line in
            var fields: [String: String] = [:]
            for (key, value) in zip(columns, line.cells) where !key.isEmpty { fields[key] = value }
            func field(_ key: String) -> String { fields[key, default: ""].trimmingCharacters(in: .whitespacesAndNewlines) }
            let name = field("name").isEmpty ? L10n.text("环境-%lld", line.number) : field("name")
            var row = ProfileImportRow(number: line.number, name: name)
            row.skipped = ["acc_id", "id", "password", "fakey", "cookie", "ip", "countrycode", "ua"].filter { !field($0).isEmpty }
            do {
                guard !line.cells.enumerated().contains(where: { !$0.element.isEmpty && (!columns.indices.contains($0.offset) || columns[$0.offset].isEmpty) }) else {
                    throw ProfileImportError(L10n.text("有数据的列缺少表头。"))
                }
                let group = field("group")
                row.group = group == "未分组" || group.lowercased() == "ungrouped" ? "" : group
                guard row.group.count <= 30 else { throw OrganizationError.groupLength }
                var profile = Profile(name: name, mode: .persistent, notes: field("remark"))
                if !field("platform").isEmpty || !field("username").isEmpty {
                    guard let domain = ProfilePlatformAccount.domain(field("platform")) else { throw ProfileAccountError.invalidPlatform }
                    profile.accounts = [ProfilePlatformAccount(platform: domain, username: field("username"))]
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
                    row.proxyPassword = parsed.password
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
                row.proxyPassword = nil
            }
            return row
        }
    }
}
