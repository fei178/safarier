import SwiftUI
import SafarierCore

extension RunState {
    var title: String {
        switch self {
        case .stopped: return L10n.text("未运行")
        case .starting: return L10n.text("正在启动")
        case .running: return L10n.text("运行中")
        }
    }
}

enum ProfileListColumn: String, CaseIterable {
    case number, group, name, state, mode, outbound, tags, notes, created, id, platform

    var title: String {
        switch self {
        case .number: return L10n.text("环境编号")
        case .group: return L10n.text("分组")
        case .tags: return L10n.text("标签")
        case .platform: return L10n.text("账号平台")
        case .name: return L10n.text("名称")
        case .state: return L10n.text("状态")
        case .mode: return L10n.text("沙盒模式")
        case .outbound: return L10n.text("上次 IP")
        case .notes: return L10n.text("备注")
        case .created: return L10n.text("创建时间")
        case .id: return L10n.text("环境 ID")
        }
    }

    var minimumWidth: CGFloat {
        switch self {
        case .number: return 76
        case .name: return 136
        case .state, .mode: return 78
        case .group: return 100
        case .outbound, .notes, .tags: return 125
        case .platform: return 254
        case .created: return 105
        case .id: return 128
        }
    }
}

struct ProfileListRow: Identifiable {
    let profile: Profile
    let number: Int?
    var groupName = L10n.text("未分组")
    var tags: [ProfileTag] = []
    var lastIP: String?
    let state: RunState
    let outbound: String
    let outboundDetail: String

    init(profile: Profile, number: Int? = nil, state: RunState, binding: ProxyBinding) {
        let name = DisplayText.proxyName(binding)
        let detail: String
        let title: String
        switch binding {
        case .proxy(let proxy):
            let address = proxy.address
            let kind = DisplayText.proxyKind(proxy.kind)
            title = profile.privateProxy == nil ? name : kind
            detail = profile.privateProxy == nil ? "\(kind) · \(address)" : address
        case .node(_, let node):
            title = node.name
            detail = DisplayText.nodeType(node.type)
        case .missingNode(_, let node):
            title = name
            detail = node
        default:
            title = name
            detail = ""
        }
        self.init(profile: profile, number: number, state: state, outbound: title, outboundDetail: detail)
    }

    init(profile: Profile, number: Int? = nil, state: RunState, outbound: String, outboundDetail: String = "") {
        self.profile = profile
        self.number = number
        self.state = state
        self.outbound = outbound
        self.outboundDetail = outboundDetail
    }
    var id: UUID { profile.id }

    func text(for column: ProfileListColumn) -> String {
        switch column {
        case .number: return number.map(String.init) ?? ""
        case .group: return groupName
        case .platform: return profile.accounts.map(\.platform).joined(separator: ", ")
        case .tags: return tags.map(\.name).joined(separator: ", ")
        case .id: return id.uuidString
        case .name: return profile.name
        case .state: return state.title
        case .mode: return DisplayText.mode(profile.mode)
        case .outbound: return lastIP ?? ""
        case .notes: return profile.notes
        case .created: return profile.createdAt.formatted(date: .numeric, time: .omitted)
        }
    }
}

enum ProfileGroupFilter: Hashable {
    case all, ungrouped, group(UUID)
}

struct ProfileListState {
    var groupFilter = ProfileGroupFilter.all
    var checked = Set<UUID>()
    var rangeAnchor: UUID?
    var scrollAnchor: UUID?
    var conditions: [ProfileFilterCondition] = []
    var search = ""
    var mode: ProfileMode?
    var state: RunState?
    var sortColumn = ProfileListColumn.created
    var ascending = false

    func visibleRows(_ rows: [ProfileListRow]) -> [ProfileListRow] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return rows.filter { row in
            guard mode == nil || row.profile.mode == mode, state == nil || row.state == state else { return false }
            switch groupFilter {
            case .all: break
            case .ungrouped where row.profile.groupID == nil: break
            case .group(let id) where row.profile.groupID == id: break
            default: return false
            }
            guard conditions.allSatisfy({ $0.matches(row) }) else { return false }
            return query.isEmpty || [row.text(for: .number), row.profile.name, row.profile.notes, row.groupName, row.text(for: .tags), row.id.uuidString, row.text(for: .platform), row.text(for: .outbound), row.outbound, row.outboundDetail]
                .contains { $0.localizedCaseInsensitiveContains(query) }
                || row.profile.accounts.contains { $0.username.localizedCaseInsensitiveContains(query) }
        }.sorted { lhs, rhs in
            let order: ComparisonResult
            if sortColumn == .created {
                order = lhs.profile.createdAt.compare(rhs.profile.createdAt)
            } else {
                order = lhs.text(for: sortColumn).localizedStandardCompare(rhs.text(for: sortColumn))
            }
            if order == .orderedSame { return lhs.id.uuidString < rhs.id.uuidString }
            return ascending ? order == .orderedAscending : order == .orderedDescending
        }
    }

    mutating func selectAll(_ rows: [ProfileListRow], checked: Bool) {
        self.checked = checked ? Set(rows.map(\.id)) : []
        rangeAnchor = checked ? rows.first?.id : nil
    }

    mutating func select(_ id: UUID, among ids: [UUID], extending: Bool, toggling: Bool) {
        guard let end = ids.firstIndex(of: id) else { return }
        if extending, let rangeAnchor, let start = ids.firstIndex(of: rangeAnchor) {
            let range = ids[min(start, end)...max(start, end)]
            checked = toggling ? checked.union(range) : Set(range)
            return
        }
        rangeAnchor = id
        if toggling {
            if !checked.insert(id).inserted { checked.remove(id) }
        } else {
            checked = [id]
        }
    }

    mutating func clearFilters() {
        search = ""
        groupFilter = .all
        mode = nil
        state = nil
        conditions.removeAll()
    }

    mutating func sort(by column: ProfileListColumn) {
        ascending = sortColumn == column ? !ascending : column != .created
        sortColumn = column
    }
}

extension ProfileListColumn {
    static func ordered(by preference: String) -> [Self] {
        var order: [Self] = []
        for name in preference.split(separator: ",") {
            if let column = Self(rawValue: String(name)), !order.contains(column) { order.append(column) }
        }
        if !order.contains(.number) { order.insert(.number, at: 0) }
        return order + allCases.filter { !order.contains($0) }
    }
}
