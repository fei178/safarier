import SwiftUI
import SafarierCore

extension ProfileTagColor {
    var tint: Color {
        switch self {
        case .blue: return .blue
        case .sky: return .cyan
        case .teal: return .teal
        case .lime: return Color(red: 0.60, green: 0.82, blue: 0.08)
        case .yellow: return .yellow
        case .orange: return .orange
        case .red: return .red
        case .purple: return .purple
        }
    }

    var title: String {
        switch self {
        case .blue: return L10n.text("蓝色")
        case .sky: return L10n.text("天蓝色")
        case .teal: return L10n.text("青色")
        case .lime: return L10n.text("绿色")
        case .yellow: return L10n.text("黄色")
        case .orange: return L10n.text("橙色")
        case .red: return L10n.text("红色")
        case .purple: return L10n.text("紫色")
        }
    }
}

struct TagSwatches: View {
    @Binding var selection: ProfileTagColor
    var body: some View {
        HStack(spacing: 5) {
            ForEach(ProfileTagColor.allCases, id: \.self) { color in
                Button { selection = color } label: {
                    Circle().fill(color.tint).frame(width: 20, height: 20).overlay {
                        if color == selection { Image(systemName: "checkmark").font(.caption.bold()).foregroundStyle(.white) }
                    }
                }.buttonStyle(.plain).accessibilityLabel(color.title)
                    .accessibilityAddTraits(selection == color ? .isSelected : [])
            }
        }
    }
}

struct ProfileTagBadge: View {
    let tag: ProfileTag
    var body: some View {
        Text(verbatim: tag.name).lineLimit(1).font(.callout)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(tag.color.tint.opacity(0.20), in: RoundedRectangle(cornerRadius: 4))
    }
}

struct ProfileOrganizationFields: View {
    let catalog: ProfileOrganization
    @Binding var values: ProfileEditorValues
    var showsGroup = true
    var showsTags = true
    var allowsCreation = true
    var inline = false
    var groupSelectionChanged: (Bool) -> Void = { _ in }
    var hasChosenGroup = false
    @State private var groupOpen = false
    @State private var tagsOpen = false
    @State private var query = ""
    @State private var color = ProfileTagColor.sky
    @FocusState private var searchFocused: Bool

    private var keyword: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var groups: [ProfileGroup] { catalog.groups + values.newOptions.groups.filter { item in !catalog.groups.contains { $0.id == item.id } } }
    private var tags: [ProfileTag] { catalog.tags + values.newOptions.tags.filter { item in !catalog.tags.contains { $0.id == item.id } } }

    @ViewBuilder var body: some View {
        if inline { inlinePicker }
        else { formPicker }
    }

    private var inlinePicker: some View {
        let isGroup = showsGroup
        let open = isGroup ? $groupOpen : $tagsOpen
        let selectedGroup = groups.first { $0.id == values.groupID }?.name ?? L10n.text("未分组")
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                if !isGroup, !values.tagIDs.isEmpty {
                    ScrollView(.horizontal) {
                        HStack(spacing: 4) {
                            ForEach(tags.filter { values.tagIDs.contains($0.id) }) { tag in
                                Button { toggle(tag.id) } label: {
                                    HStack(spacing: 2) {
                                        ProfileTagBadge(tag: tag)
                                        Image(systemName: "xmark").font(.caption2)
                                    }
                                }.buttonStyle(.plain).accessibilityLabel(L10n.text("移除标签「%@」", tag.name))
                            }
                        }
                    }.scrollIndicators(.hidden).frame(maxWidth: 230)
                }
                if isGroup && hasChosenGroup && !groupOpen {
                    Button {
                        query = ""
                        groupOpen = true
                        searchFocused = true
                    } label: {
                        Text(verbatim: selectedGroup).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                } else {
                    TextField(isGroup ? L10n.text("查找分组 / 创建分组") : tagSearchTitle,
                              text: Binding(get: { query }, set: { text in
                                  guard text != query else { return }
                                  query = text
                                  open.wrappedValue = true
                                  if isGroup { groupSelectionChanged(false) }
                              }))
                        .textFieldStyle(.plain).focused($searchFocused)
                        .onSubmit { submit(isGroup: isGroup) }
                }
                Button { open.wrappedValue.toggle(); searchFocused = open.wrappedValue } label: {
                    Image(systemName: open.wrappedValue ? "chevron.up" : "chevron.down")
                }.buttonStyle(.plain).accessibilityLabel(isGroup ? L10n.text("分组") : L10n.text("标签"))
            }
            .padding(.horizontal, 10).frame(height: 40)
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(open.wrappedValue ? Color.accentColor : Color.secondary.opacity(0.45)))
            if open.wrappedValue {
                VStack(alignment: .leading, spacing: 6) {
                    optionList(isGroup: isGroup)
                }.padding(8).frame(maxWidth: .infinity)
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.accentColor.opacity(0.7)))
            }
        }
        .onChange(of: searchFocused) { if searchFocused { open.wrappedValue = true } }
        .onAppear { open.wrappedValue = true; searchFocused = true }
    }

    private var formPicker: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                if showsGroup {
                    Button { query = ""; groupOpen = true } label: {
                        HStack {
                            Text(groups.first { $0.id == values.groupID }?.name ?? L10n.text("未分组"))
                            Spacer()
                            Image(systemName: "chevron.down").font(.caption)
                        }.frame(maxWidth: 350).padding(.vertical, 4)
                    }.popover(isPresented: $groupOpen) { choices(isGroup: true) }
                }
                if showsTags {
                    Button { query = ""; tagsOpen = true } label: {
                        HStack {
                            Label("标签", systemImage: "tag.fill")
                            Image(systemName: "chevron.down").font(.caption)
                        }.padding(.vertical, 4)
                    }.popover(isPresented: $tagsOpen) { choices(isGroup: false) }
                }
            }
            if showsTags && !values.tagIDs.isEmpty {
                ScrollView(.horizontal) {
                    HStack { ForEach(tags.filter { values.tagIDs.contains($0.id) }) { ProfileTagBadge(tag: $0) } }
                }.scrollIndicators(.hidden)
            }
        }
    }

    private var tagSearchTitle: String {
        allowsCreation ? L10n.text("查找标签 / 创建标签") : L10n.text("查找标签")
    }

    private func choices(isGroup: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField(isGroup ? L10n.text("查找分组 / 创建分组") : tagSearchTitle, text: $query)
                .textFieldStyle(.roundedBorder).focused($searchFocused)
                .onSubmit { submit(isGroup: isGroup) }
            Divider()
            optionList(isGroup: isGroup)
        }.padding(12).frame(width: 320).onAppear { searchFocused = true }
    }

    @ViewBuilder private func optionList(isGroup: Bool) -> some View {
        let matchingGroups = groups.filter { matches($0.name) }
        let matchingTags = tags.filter { matches($0.name) }
        let showUngrouped = matches(L10n.text("未分组"))
        let optionCount = isGroup ? matchingGroups.count + (showUngrouped ? 1 : 0) : matchingTags.count
        if canCreate(isGroup: isGroup) {
            Button(L10n.text("创建「%@」", keyword)) { submit(isGroup: isGroup) }
            if !isGroup { TagSwatches(selection: $color) }
            Divider()
        }
        ScrollView {
            VStack(alignment: .leading, spacing: 3) {
                if isGroup {
                    if showUngrouped { groupOption(nil, name: L10n.text("未分组")) }
                    ForEach(matchingGroups) { group in groupOption(group.id, name: group.name) }
                } else {
                    ForEach(matchingTags) { tag in
                        Button { toggle(tag.id) } label: {
                            HStack {
                                ProfileTagBadge(tag: tag)
                                Spacer()
                                if values.tagIDs.contains(tag.id) { Image(systemName: "checkmark") }
                            }.padding(4).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                    if matchingTags.isEmpty, !canCreate(isGroup: false) {
                        Text("暂无数据").foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.vertical, 5)
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.frame(height: min(180, CGFloat(max(1, optionCount)) * 30))
    }

    private func groupOption(_ id: UUID?, name: String) -> some View {
        Button { values.groupID = id; finishGroupSelection() } label: {
            HStack {
                Text(name)
                Spacer()
                if id == values.groupID { Image(systemName: "checkmark") }
            }.padding(4).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private func matches(_ name: String) -> Bool { keyword.isEmpty || name.localizedCaseInsensitiveContains(keyword) }

    private func canCreate(isGroup: Bool) -> Bool {
        guard allowsCreation, !keyword.isEmpty else { return false }
        let names = isGroup ? groups.map(\.name) + [L10n.text("未分组")] : tags.map(\.name)
        return (!isGroup || keyword.count <= 30) && !names.contains { $0.caseInsensitiveCompare(keyword) == .orderedSame }
    }

    private func submit(isGroup: Bool) {
        if isGroup {
            if let match = groups.first(where: { $0.name.caseInsensitiveCompare(keyword) == .orderedSame }) {
                values.groupID = match.id
            } else if keyword == L10n.text("未分组") {
                values.groupID = nil
            } else if canCreate(isGroup: true) {
                let group = ProfileGroup(name: keyword)
                values.newOptions.groups.append(group)
                values.groupID = group.id
            } else { return }
            finishGroupSelection()
        } else if let match = tags.first(where: { $0.name.caseInsensitiveCompare(keyword) == .orderedSame }) {
            toggle(match.id)
            query = ""
        } else if canCreate(isGroup: false) {
            let tag = ProfileTag(name: keyword, color: color)
            values.newOptions.tags.append(tag)
            values.tagIDs.append(tag.id)
            query = ""
        }
    }

    private func finishGroupSelection() {
        if inline { searchFocused = false; query = "" }
        groupOpen = false
        groupSelectionChanged(true)
    }

    private func toggle(_ id: UUID) {
        if values.tagIDs.contains(id) { values.tagIDs.removeAll { $0 == id } }
        else { values.tagIDs.append(id) }
    }
}
