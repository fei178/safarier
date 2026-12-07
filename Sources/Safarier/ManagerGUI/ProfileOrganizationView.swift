import SwiftUI
import SafarierCore

struct ProfileManagementView: View {
    @ObservedObject var model: ManagerModel
    @State private var showGroups = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 20) {
                tab("环境列表", groups: false)
                tab("分组管理", groups: true)
            }.padding(.horizontal, 20)
            Divider()
            if showGroups {
                ProfileGroupsView(model: model) { id in
                    model.profileList.clearFilters()
                    model.profileList.groupFilter = id.map(ProfileGroupFilter.group) ?? .ungrouped
                    showGroups = false
                }
            } else { ProfileListView(model: model) }
        }
    }

    private func tab(_ title: LocalizedStringKey, groups: Bool) -> some View {
        Button { showGroups = groups } label: {
            Text(title).fontWeight(.semibold).padding(.vertical, 12)
                .foregroundStyle(groups == showGroups ? Color.accentColor : .secondary)
                .overlay(alignment: .bottom) {
                    if groups == showGroups { Rectangle().fill(Color.accentColor).frame(height: 2) }
                }
        }.buttonStyle(.plain).accessibilityAddTraits(groups == showGroups ? .isSelected : [])
    }
}

private enum GroupAction: Identifiable {
    case create, edit(ProfileGroup), merge(ProfileGroup), delete([ProfileGroup])
    var id: String {
        switch self {
        case .create: return "new"
        case .merge(let group): return "merge-" + group.id.uuidString
        case .edit(let group): return "edit-" + group.id.uuidString
        case .delete(let groups): return "delete-" + groups.map { $0.id.uuidString }.joined(separator: ",")
        }
    }
}

private struct ProfileGroupsView: View {
    @ObservedObject var model: ManagerModel
    let openGroup: (UUID?) -> Void
    @State private var query = ""
    @State private var checked = Set<UUID>()
    @State private var action: GroupAction?
    @State private var sort = GroupSort.created
    @State private var ascending = false

    private enum GroupSort { case name, count, notes, created }

    private func sortedGroups(counts: [UUID?: Int]) -> [ProfileGroup] {
        model.organization.groups.filter { matches($0.name) || matches($0.notes) }.sorted { lhs, rhs in
            if lhs.isPinned != rhs.isPinned { return lhs.isPinned }
            let order: ComparisonResult
            switch sort {
            case .name: order = lhs.name.localizedStandardCompare(rhs.name)
            case .count: order = NSNumber(value: counts[lhs.id, default: 0]).compare(NSNumber(value: counts[rhs.id, default: 0]))
            case .notes: order = lhs.notes.localizedStandardCompare(rhs.notes)
            case .created: order = lhs.createdAt.compare(rhs.createdAt)
            }
            if order == .orderedSame { return lhs.id.uuidString < rhs.id.uuidString }
            return ascending ? order == .orderedAscending : order == .orderedDescending
        }
    }

    private func heading(_ title: LocalizedStringKey, field: GroupSort) -> some View {
        Button {
            ascending = field == sort ? !ascending : field != .created
            sort = field
        } label: {
            HStack(spacing: 3) {
                Text(title)
                if field == sort { Image(systemName: ascending ? "chevron.up" : "chevron.down").font(.caption2) }
            }
        }.buttonStyle(.plain)
    }

    var body: some View {
        let counts = Dictionary(grouping: model.profiles, by: \.groupID).mapValues(\.count)
        let visible = sortedGroups(counts: counts)
        let selected = visible.filter { checked.contains($0.id) }
        VStack(spacing: 0) {
            HStack {
                TextField("搜索分组", text: $query).textFieldStyle(.roundedBorder).frame(maxWidth: 280)
                Button { action = .delete(selected) } label: { Image(systemName: "trash") }
                    .accessibilityLabel("删除分组").disabled(selected.isEmpty)
                Spacer()
                Button("创建分组") { action = .create }.buttonStyle(.borderedProminent)
            }.padding(16)
            Grid(alignment: .leading, horizontalSpacing: 12) {
                GridRow {
                    Toggle("全选", isOn: Binding(get: { !visible.isEmpty && selected.count == visible.count }, set: {
                        checked = $0 ? Set(visible.map(\.id)) : []
                    })).toggleStyle(.checkbox).labelsHidden().disabled(visible.isEmpty)
                    heading("分组", field: .name).frame(maxWidth: .infinity, alignment: .leading)
                    heading("分组环境总数", field: .count).frame(width: 100)
                    heading("备注", field: .notes).frame(maxWidth: .infinity, alignment: .leading)
                    heading("创建时间", field: .created).frame(width: 108)
                    Text("操作").frame(width: 105)
                }.fontWeight(.medium)
            }.padding(.horizontal, 20).padding(.vertical, 9).background(.quaternary.opacity(0.35))
            Divider()
            ScrollView {
                LazyVStack(spacing: 0) {
                    if matches(L10n.text("未分组")) { row(nil, count: counts[nil, default: 0]) }
                    ForEach(visible) { group in
                        row(group, count: counts[group.id, default: 0])
                    }
                }
            }
        }
        .onChange(of: visible.map(\.id)) { _, ids in checked.formIntersection(ids) }
        .sheet(item: $action) { GroupDialog(model: model, action: $0) }
    }

    private func matches(_ name: String) -> Bool { query.isEmpty || name.localizedCaseInsensitiveContains(query) }

    private func row(_ group: ProfileGroup?, count: Int) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Toggle("选择分组", isOn: Binding(get: { group.map { checked.contains($0.id) } ?? false }, set: { value in
                    guard let group else { return }
                    if value { checked.insert(group.id) } else { checked.remove(group.id) }
                })).toggleStyle(.checkbox).labelsHidden().disabled(group == nil)
                HStack(spacing: 4) {
                    if group?.isPinned == true { Image(systemName: "pin.fill").font(.caption) }
                    Button(group?.name ?? L10n.text("未分组")) { openGroup(group?.id) }.buttonStyle(.link)
                }.frame(maxWidth: .infinity, alignment: .leading)
                Text(verbatim: String(count)).monospacedDigit().frame(width: 100)
                Text(verbatim: group?.notes ?? "—").lineLimit(1).help(group?.notes ?? "")
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(group?.createdAt.formatted(date: .numeric, time: .shortened) ?? "—")
                    .font(.caption.monospacedDigit()).frame(width: 108)
                HStack {
                    Button("刷新") { model.reload() }
                    if let group {
                        Menu {
                            Button("修改") { action = .edit(group) }
                            Button("合并") { action = .merge(group) }.disabled(model.organization.groups.count < 2)
                            Button(group.isPinned ? L10n.text("取消置顶") : L10n.text("置顶")) {
                                var updated = group
                                updated.isPinned.toggle()
                                do { try model.workspace.profiles.saveGroup(updated, replacing: group); model.reload() }
                                catch { model.message = .init(title: L10n.text("分组管理"), detail: error.localizedDescription) }
                            }
                            Button("删除", role: .destructive) { action = .delete([group]) }
                        } label: { Image(systemName: "ellipsis") }.menuIndicator(.hidden)
                            .fixedSize().accessibilityLabel("更多操作")
                    }
                }.buttonStyle(.borderless).frame(width: 105)
            }.padding(.horizontal, 20).frame(height: 44)
            Divider()
        }
    }
}

private struct GroupDialog: View {
    @ObservedObject var model: ManagerModel
    let action: GroupAction
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var notes: String
    @State private var destination: UUID?
    @State private var error: String?

    init(model: ManagerModel, action: GroupAction) {
        self.model = model
        self.action = action
        if case .edit(let group) = action {
            _name = State(initialValue: group.name)
            _notes = State(initialValue: group.notes)
        } else {
            _name = State(initialValue: "")
            _notes = State(initialValue: "")
        }
    }

    private var title: String {
        switch action {
        case .create: return L10n.text("创建分组")
        case .edit: return L10n.text("编辑分组")
        case .merge: return L10n.text("合并分组")
        case .delete: return L10n.text("删除分组")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title).font(.title2.bold())
            if case .merge(let group) = action {
                Text(L10n.text("将所选分组中的环境合并到「%@」，随后移除所选分组。", group.name))
                Picker("合并分组", selection: $destination) {
                    Text("请选择").tag(UUID?.none)
                    ForEach(model.organization.groups.filter { $0.id != group.id }) { Text($0.name).tag(Optional($0.id)) }
                }
            } else if case .delete(let groups) = action {
                Text(L10n.text("删除「%@」后，组内环境将移入未分组，网站数据会保留。", groups.map(\.name).joined(separator: ", ")))
                    .lineLimit(4)
            } else {
                ProfileFormRow("分组名称") {
                    HStack {
                        TextField("请编辑新分组", text: $name)
                        Text(verbatim: "\(name.count) / 30").font(.caption.monospacedDigit())
                    }
                }
                ProfileFormRow("备注") {
                    VStack(alignment: .trailing) {
                        TextField("请输入备注", text: $notes, axis: .vertical).lineLimit(2...5)
                        Text(verbatim: "\(notes.count) / 200").font(.caption.monospacedDigit())
                    }
                }
            }
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                Button("确定", action: save).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding(.leading, 98)
        }.padding(24).frame(width: 520)
    }

    private func save() {
        do {
            let repository = model.workspace.profiles
            switch action {
            case .create: try repository.saveGroup(ProfileGroup(name: name, notes: notes), replacing: nil)
            case .edit(let old):
                var updated = old
                updated.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
                updated.notes = notes
                try repository.saveGroup(updated, replacing: old)
            case .merge(let group):
                guard let source = model.organization.groups.first(where: { $0.id == destination }) else { throw OrganizationError.changed }
                try repository.removeGroups([source], movingMembersTo: group.id)
            case .delete(let groups): try repository.removeGroups(groups)
            }
            model.reload()
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

struct MembershipTarget: Identifiable {
    let id = UUID()
    let profiles: [Profile]
    let editsGroup: Bool
}

struct MembershipDialog: View {
    @ObservedObject var model: ManagerModel
    let target: MembershipTarget
    @State private var values: ProfileEditorValues
    @State private var remove = false
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    init(model: ManagerModel, target: MembershipTarget) {
        self.model = model
        self.target = target
        _values = State(initialValue: ProfileEditorValues(original: target.profiles.count == 1 ? target.profiles.first : nil))
    }

    @State private var choseGroup = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(target.editsGroup ? L10n.text("移动") : L10n.text("修改标签")).font(.system(size: 19, weight: .semibold))
                Spacer()
                Button { dismiss() } label: { Image(systemName: "xmark").frame(width: 28, height: 28) }
                    .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("关闭")
            }.padding(.horizontal, 24).frame(height: 60)
            Divider()
            VStack(alignment: .leading, spacing: 20) {
                ProfileSelectionNumbers(numbers: target.profiles.compactMap { model.profileNumbers[$0.id] })
                if !target.editsGroup && target.profiles.count > 1 {
                    ProxyFormRow("操作") {
                        Picker("操作", selection: $remove) {
                            Text("添加标签").tag(false)
                            Text("移除标签").tag(true)
                        }.labelsHidden().pickerStyle(.segmented).fixedSize()
                    }
                }
                HStack(alignment: .top, spacing: 24) {
                    Text(target.editsGroup ? L10n.text("分组") : L10n.text("标签")).frame(width: 100, height: 40, alignment: .trailing)
                    ProfileOrganizationFields(catalog: model.organization, values: $values, showsGroup: target.editsGroup,
                                              showsTags: !target.editsGroup, allowsCreation: !remove, inline: true,
                                              groupSelectionChanged: { choseGroup = $0 }, hasChosenGroup: choseGroup)
                        .frame(width: 512)
                }
                if let error { Text(error).foregroundStyle(.red).padding(.leading, 124) }
                HStack(spacing: 22) {
                    Button("确定", action: save).buttonStyle(ProfileConfirmStyle())
                        .disabled(target.editsGroup && !choseGroup)
                    Button("取消") { dismiss() }.buttonStyle(.plain).foregroundStyle(.secondary).keyboardShortcut(.cancelAction)
                }.padding(.leading, 124)
            }.padding(24)
        }.frame(width: 780, alignment: .leading)
        .background(Color(nsColor: .textBackgroundColor))
        .onChange(of: remove) { values = ProfileEditorValues(original: nil) }
    }

    private func save() {
        do {
            guard !target.profiles.contains(where: { model.hasPendingEdits($0.id) }) else { throw ProfileEditorError.changedExternally }
            let change: ProfileMembershipChange
            if target.editsGroup { change = .move(values.groupID) }
            else if target.profiles.count == 1 { change = .setTags(values.tagIDs) }
            else { change = remove ? .removeTags(values.tagIDs) : .addTags(values.tagIDs) }
            try model.workspace.profiles.changeMembership(of: target.profiles, to: change, creating: values.selectedNewOptions)
            model.reload()
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

struct ProfileSelectionNumbers: View {
    let numbers: [Int]
    @State private var expanded = false

    var body: some View {
        ProxyFormRow("环境编号") {
            HStack {
                ScrollView(.horizontal) {
                    HStack {
                        ForEach(expanded ? numbers[...] : numbers.prefix(3), id: \.self) { ProfileNumberBadge(number: $0) }
                    }
                }.scrollIndicators(.hidden).fixedSize(horizontal: numbers.count <= 3, vertical: false)
                if numbers.count > 3 {
                    Button(expanded ? L10n.text("收起") : L10n.text("展示全部（%lld）", numbers.count)) { expanded.toggle() }
                        .buttonStyle(.link)
                }
            }
        }
    }
}
