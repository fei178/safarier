import AppKit
import SwiftUI
import SafarierCore

private struct QuickEditTarget: Identifiable {
    let profile: Profile
    let field: ProfileQuickField
    var id: UUID { profile.id }
}

struct ProfileListView: View {
    @ObservedObject var model: ManagerModel
    @AppStorage("manager.profileList.hiddenColumns") private var hiddenColumns = ""
    @AppStorage("manager.profileList.columnOrder") private var columnOrder = ""
    @AppStorage("manager.profileList.columnWidths") private var columnWidths = ProfileListColumnWidths()
    @AppStorage("manager.profileList.showID") private var showID = false
    @AppStorage("manager.profileList.rowHeight") private var rowHeight = 44
    @GestureState private var columnDrag: (column: ProfileListColumn, translation: CGFloat)?
    @State private var showSettings = false
    @State private var showFilters = false
    @State private var quickEdit: QuickEditTarget?
    @State private var membership: MembershipTarget?
    @State private var exportTarget: ProfileExportTarget?
    @State private var showTagManager = false
    @State private var proxyEdit: Profile?
    @State private var accountEdit: Profile?
    @State private var hoveredRow: UUID?
    @State private var firstVisibleID: UUID?
    @FocusState private var searchFocused: Bool

    private let selectionWidth: CGFloat = 40
    private let actionsWidth: CGFloat = 126

    private var orderedColumns: [ProfileListColumn] {
        ProfileListColumn.ordered(by: columnOrder)
    }

    private var columns: [ProfileListColumn] {
        let hidden = Set(hiddenColumns.split(separator: ",").map(String.init))
        return orderedColumns.filter { column in
            switch column {
            case .name: return true
            case .id: return showID
            default: return !hidden.contains(column.rawValue)
            }
        }
    }

    private var rows: [ProfileListRow] {
        let groups = Dictionary(uniqueKeysWithValues: model.organization.groups.map { ($0.id, $0.name) })
        let tags = Dictionary(uniqueKeysWithValues: model.organization.tags.map { ($0.id, $0) })
        return model.profileList.visibleRows(model.profiles.map { profile in
            var row = ProfileListRow(profile: profile, number: model.profileNumbers[profile.id],
                                     state: model.runState(profile.id), binding: model.proxyBinding(for: profile))
            if let id = profile.groupID, let name = groups[id] { row.groupName = name }
            row.lastIP = model.lastIPs[profile.id.uuidString]
            row.tags = profile.tagIDs.compactMap { tags[$0] }
            return row
        })
    }

    var body: some View {
        let visible = rows
        let ids = visible.map(\.id)
        let checked = visible.filter { model.profileList.checked.contains($0.id) }
        VStack(alignment: .leading, spacing: 0) {
            filters.padding(.horizontal, 20).padding(.top, 12)
            actions(checked).padding(.horizontal, 20).padding(.vertical, 12)
            Divider()
            GeometryReader { outer in
                let fixedWidth = selectionWidth + actionsWidth
                let displayed = columnWidths.layout(columns, availableWidth: outer.size.width - fixedWidth, drag: columnDrag)
                let width = max(outer.size.width, displayed.reduce(fixedWidth) { $0 + $1.width })
                ScrollView(.horizontal) {
                    GeometryReader { inner in
                        let offset = min(max(0, -inner.frame(in: .named("profileTable")).minX), width - outer.size.width)
                        VStack(spacing: 0) {
                            header(visible, columns: displayed, offset: offset, viewport: outer.size.width)
                            Divider()
                            if visible.isEmpty {
                                emptyList.frame(width: outer.size.width, height: max(0, outer.size.height - 36))
                                    .frame(maxWidth: .infinity, alignment: .leading).offset(x: offset)
                            } else {
                                ScrollViewReader { reader in
                                    ScrollView {
                                        LazyVStack(spacing: 0) {
                                            ForEach(visible) { row in
                                                profileRow(row, ids: ids, columns: displayed,
                                                           offset: offset, viewport: outer.size.width)
                                                    .id(row.id)
                                            }
                                        }
                                        .onGeometryChange(for: UUID?.self) { geometry in
                                            let top = -geometry.frame(in: .named("profileRows")).minY
                                            let index = min(max(0, Int(floor(top / CGFloat(rowHeight)))), ids.count - 1)
                                            return ids.indices.contains(index) ? ids[index] : nil
                                        } action: { id in
                                            if let id { firstVisibleID = id }
                                        }
                                    }
                                    .coordinateSpace(name: "profileRows")
                                    .task {
                                        // 列表重新挂载时，等滚动区域完成布局后再定位；初始的顶部位置不写回快照。
                                        await Task.yield()
                                        guard !Task.isCancelled else { return }
                                        if !revealRequestedRow(using: reader, ids: ids),
                                           let anchor = model.profileList.scrollAnchor, ids.contains(anchor) {
                                            reader.scrollTo(anchor, anchor: .top)
                                        }
                                    }
                                    .onChange(of: ids) { _ = revealRequestedRow(using: reader, ids: ids) }
                                    .onChange(of: model.profileListScrollRequest) { _ = revealRequestedRow(using: reader, ids: ids) }
                                }
                            }
                        }
                    }.frame(width: width, height: outer.size.height)
                }.coordinateSpace(name: "profileTable")
            }
            Divider()
            HStack {
                Text(L10n.text("共 %lld 个环境", visible.count))
                if !checked.isEmpty { Text(L10n.text("已选择 %lld 个", checked.count)) }
                Spacer()
                if let id = model.profileListRevealID, !ids.contains(id), model.profile(id) != nil {
                    Text("此环境不符合当前筛选")
                    Button("清除筛选并定位") {
                        model.profileListScrollRequest = id
                        model.profileList.clearFilters()
                    }
                    Button {
                        model.profileListRevealID = nil
                        model.profileListScrollRequest = nil
                    } label: { Image(systemName: "xmark") }.buttonStyle(.plain).accessibilityLabel("关闭提示")
                } else if !model.requestedStops.isEmpty {
                    Text("已请求结束。如出现关闭确认，请在浏览窗口中处理。").lineLimit(2)
                }
            }.font(.callout).foregroundStyle(.secondary).padding(.horizontal, 20).frame(height: 36)
        }
        .background(Color(nsColor: .controlBackgroundColor))
        .sheet(item: $exportTarget) { ProfileExportDialog(target: $0) }
        .sheet(item: $membership) { MembershipDialog(model: model, target: $0) }
        .sheet(isPresented: $showTagManager) { ProfileTagManager(model: model) }
        .sheet(item: $quickEdit) { target in
            ProfileListQuickEditor(model: model, profile: target.profile, field: target.field)
        }
        .sheet(item: $proxyEdit) { profile in
            ProfileProxyQuickEditor(model: model, profile: profile)
        }
        .sheet(item: $accountEdit) { ProfileAccountQuickEditor(model: model, profile: $0) }
        .onChange(of: ids, initial: true) { _, current in
            let remaining = model.profileList.checked.intersection(current)
            if remaining != model.profileList.checked { model.profileList.checked = remaining }
            if let anchor = model.profileList.rangeAnchor, !current.contains(anchor) {
                model.profileList.rangeAnchor = nil
            }
            processReveal(visibleIDs: current)
        }
        .onChange(of: model.profileListRevealID) { processReveal(visibleIDs: ids) }
        .onDisappear {
            if let firstVisibleID { model.profileList.scrollAnchor = firstVisibleID }
        }
    }

    private func processReveal(visibleIDs: [UUID]) {
        if let target = model.profileListRevealID, visibleIDs.contains(target) || model.profile(target) == nil {
            model.profileListRevealID = nil
        }
    }

    @discardableResult
    private func revealRequestedRow(using reader: ScrollViewProxy, ids: [UUID]) -> Bool {
        guard let target = model.profileListScrollRequest, ids.contains(target) else { return false }
        model.profileList.checked = [target]
        model.profileList.rangeAnchor = target
        reader.scrollTo(target, anchor: .top)
        model.profileListScrollRequest = nil
        return true
    }

    private var filters: some View {
        HStack(spacing: 8) {
            Picker("分组", selection: $model.profileList.groupFilter) {
                Text("全部分组").tag(ProfileGroupFilter.all)
                Text("未分组").tag(ProfileGroupFilter.ungrouped)
                ForEach(model.organization.groups) { group in Text(group.name).tag(ProfileGroupFilter.group(group.id)) }
            }.labelsHidden().frame(maxWidth: 150)
            HStack {
                Button { searchFocused = true } label: { Image(systemName: "magnifyingglass") }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .keyboardShortcut("f", modifiers: .command).accessibilityLabel("搜索环境")
                TextField("搜索编号、名称、标签或 IP", text: $model.profileList.search)
                    .textFieldStyle(.plain).focused($searchFocused)
                if !model.profileList.search.isEmpty {
                    Button { model.profileList.search = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).help("清除搜索")
                }
            }
            .padding(.horizontal, 9).frame(height: 30)
            .background(.background, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary))
            Picker("状态", selection: $model.profileList.state) {
                Text("全部状态").tag(RunState?.none)
                ForEach(RunState.allCases, id: \.self) { Text($0.title).tag(Optional($0)) }
            }.labelsHidden().fixedSize()
            Picker("沙盒模式", selection: $model.profileList.mode) {
                Text("全部模式").tag(ProfileMode?.none)
                ForEach(ProfileMode.allCases, id: \.self) { Text(DisplayText.mode($0)).tag(Optional($0)) }
            }.labelsHidden().fixedSize()
            Button {
                showFilters.toggle()
            } label: {
                Label(model.profileList.conditions.isEmpty ? L10n.text("组合筛选") :
                      L10n.text("组合筛选（%lld）", model.profileList.conditions.count), systemImage: "line.3.horizontal.decrease")
            }
            .popover(isPresented: $showFilters) { ProfileListFilterEditor(conditions: $model.profileList.conditions) }
            .help(model.profileList.conditions.map(\.description).joined(separator: "\n"))
        }
    }

    private func actions(_ checked: [ProfileListRow]) -> some View {
        let launchable = checked.map(\.profile).filter(model.canLaunch)
        let running = checked.filter { $0.state == .running }.map(\.profile)
        return HStack(spacing: 8) {
            Button { launchable.forEach(model.launch) } label: {
                Label(L10n.text("打开（%lld）", launchable.count), systemImage: "play")
            }.disabled(launchable.isEmpty)
            Button { running.forEach(model.stop) } label: {
                Label(L10n.text("结束（%lld）", running.count), systemImage: "stop")
            }.disabled(running.isEmpty)
            Menu {
                Button("导出已选") { exportTarget = ProfileExportTarget(rows: checked) }
            } label: { Label("导出", systemImage: "square.and.arrow.up") }
            .fixedSize().disabled(checked.isEmpty)
            Button("移动") { membership = MembershipTarget(profiles: checked.map(\.profile), editsGroup: true) }
                .disabled(checked.isEmpty)
            Button(role: .destructive) {
                model.confirmation = .deleteProfiles(checked.map(\.profile))
            } label: {
                Label(L10n.text("批量删除（%lld）", checked.count), systemImage: "trash")
            }
            .disabled(checked.isEmpty || checked.contains { $0.state != .stopped || model.purging.contains($0.id) || model.deletingProfiles.contains($0.id) })
            Menu("标签") {
                Button("修改标签") { membership = MembershipTarget(profiles: checked.map(\.profile), editsGroup: false) }
                    .disabled(checked.isEmpty)
                Button("标签管理") { showTagManager = true }
            }.fixedSize()
            Spacer()
            Button { model.reload() } label: { Image(systemName: "arrow.clockwise") }
                .help("重新读取数据").accessibilityLabel("重新读取数据")
        }
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("列表设置").font(.headline)
            Picker("行高", selection: $rowHeight) {
                Text("紧凑").tag(34)
                Text("标准").tag(44)
                Text("宽松").tag(56)
            }.pickerStyle(.segmented)
            Divider()
            ForEach(orderedColumns, id: \.self) { column in
                HStack {
                    Image(systemName: "line.3.horizontal").foregroundStyle(.secondary)
                        .draggable(column.rawValue).help("拖动调整列顺序")
                    Toggle(column.title, isOn: Binding(get: { columns.contains(column) },
                                                      set: { setVisible($0, column: column) }))
                        .disabled(column == .name)
                    Spacer()
                    Button { move(column, by: -1) } label: { Image(systemName: "chevron.up") }
                        .accessibilityLabel("上移").disabled(column == orderedColumns.first)
                    Button { move(column, by: 1) } label: { Image(systemName: "chevron.down") }
                        .accessibilityLabel("下移").disabled(column == orderedColumns.last)
                }.buttonStyle(.borderless).contentShape(Rectangle())
                .dropDestination(for: String.self) { items, _ in
                    guard let raw = items.first, let source = ProfileListColumn(rawValue: raw) else { return false }
                    return move(source, to: column)
                }
            }
            Divider()
            Button("恢复默认布局") {
                hiddenColumns = ""
                showID = false
                columnOrder = ""
                columnWidths = ProfileListColumnWidths()
                rowHeight = 44
            }
        }.padding(16).frame(width: 250)
    }

    private func setVisible(_ visible: Bool, column: ProfileListColumn) {
        if column == .id { showID = visible; return }
        var hidden = Set(hiddenColumns.split(separator: ",").map(String.init))
        if visible { hidden.remove(column.rawValue) } else { hidden.insert(column.rawValue) }
        hiddenColumns = hidden.sorted().joined(separator: ",")
    }

    private func move(_ column: ProfileListColumn, by step: Int) {
        let order = orderedColumns
        guard let index = order.firstIndex(of: column), order.indices.contains(index + step) else { return }
        _ = move(column, to: order[index + step])
    }

    private func move(_ source: ProfileListColumn, to target: ProfileListColumn) -> Bool {
        var order = orderedColumns
        guard source != target, let start = order.firstIndex(of: source), let end = order.firstIndex(of: target) else { return false }
        order.remove(at: start)
        order.insert(source, at: end)
        columnOrder = order.map(\.rawValue).joined(separator: ",")
        return true
    }

    @ViewBuilder private var emptyList: some View {
        if model.profiles.isEmpty {
            ContentUnavailableView {
                Label("还没有环境", systemImage: "rectangle.stack")
            } actions: {
                Button("新建环境…") { model.startNewProfile() }.buttonStyle(.borderedProminent)
            }
        } else {
            ContentUnavailableView {
                Label("没有匹配的环境", systemImage: "magnifyingglass")
            } actions: {
                Button("清除筛选") { model.profileList.clearFilters() }
            }
        }
    }

    private func resizeHandle(_ item: ProfileListColumnWidths.Item) -> some View {
        Divider().frame(height: 16).frame(width: 10, height: 34)
            .contentShape(Rectangle())
            .onHover { inside in
                if !inside { NSCursor.pop() }
                else if #available(macOS 15, *) { NSCursor.columnResize.push() }
                else { NSCursor.resizeLeftRight.push() }
            }
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .updating($columnDrag) { value, drag, _ in
                    drag = (item.id, value.translation.width)
                }
                .onEnded { value in columnWidths.resize(item, by: value.translation.width) })
            .help("拖动调整列宽")
    }

    private func header(_ visible: [ProfileListRow], columns: [ProfileListColumnWidths.Item],
                        offset: CGFloat, viewport: CGFloat) -> some View {
        let all = !visible.isEmpty && visible.allSatisfy { model.profileList.checked.contains($0.id) }
        let any = visible.contains { model.profileList.checked.contains($0.id) }
        // 两个聚合值相异时，系统复选框呈现半选状态。批量切换只需一次更新集合。
        let selection = [all, any].map { current in
            Binding(get: { current }, set: { value in
                if current != value { model.profileList.selectAll(visible, checked: value) }
            })
        }
        let background = Color(nsColor: .windowBackgroundColor)
        return HStack(spacing: 0) {
            ForEach(columns) { item in
                HStack(spacing: 0) {
                    Button { model.profileList.sort(by: item.id) } label: {
                        HStack(spacing: 3) {
                            Text(item.id.title)
                            if model.profileList.sortColumn == item.id {
                                Image(systemName: model.profileList.ascending ? "chevron.up" : "chevron.down").font(.caption2)
                            }
                        }.lineLimit(1).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    resizeHandle(item)
                }.frame(width: item.width)
            }
        }
        .padding(.leading, selectionWidth).padding(.trailing, actionsWidth)
        .frame(minWidth: viewport, alignment: .leading)
        .frame(height: 34).background(background)
        .overlay(alignment: .leading) {
            Toggle(sources: selection, isOn: \.self) { Text("全选") }
                .labelsHidden().toggleStyle(.checkbox).disabled(visible.isEmpty)
            .frame(width: selectionWidth, height: 34).background(background).offset(x: offset)
        }
        .overlay(alignment: .leading) {
            HStack {
                Spacer()
                Text("操作")
                Spacer()
                Button { showSettings.toggle() } label: { Image(systemName: "slider.horizontal.3") }
                    .buttonStyle(.borderless).help("列表设置").accessibilityLabel("列表设置")
                    .popover(isPresented: $showSettings) { settings }
            }.padding(.trailing, 10).frame(width: actionsWidth, height: 34).background(background)
                .offset(x: offset + viewport - actionsWidth)
        }.font(.callout.weight(.medium)).foregroundStyle(.secondary)
    }

    private func profileRow(_ row: ProfileListRow, ids: [UUID], columns: [ProfileListColumnWidths.Item],
                            offset: CGFloat, viewport: CGFloat) -> some View {
        let profile = row.profile
        let checked = model.profileList.checked.contains(row.id)
        let background = rowBackground(checked: checked, hovered: hoveredRow == row.id)
        return HStack(spacing: 0) {
            ForEach(columns) { item in
                cell(item.id, row: row, ids: ids).lineLimit(1).padding(.trailing, 7)
                    .frame(width: item.width, alignment: .leading).clipped()
            }
        }
        .padding(.leading, selectionWidth).padding(.trailing, actionsWidth)
        .frame(minWidth: viewport, alignment: .leading)
        .frame(height: CGFloat(rowHeight))
        .background {
            background.contentShape(Rectangle()).onTapGesture { select(row.id, among: ids, checkbox: false) }
        }
        .overlay(alignment: .leading) {
            Toggle(profile.name, isOn: Binding(get: { checked }, set: { _ in select(row.id, among: ids, checkbox: true) }))
                .labelsHidden().toggleStyle(.checkbox).frame(width: selectionWidth, height: CGFloat(rowHeight))
                .background(background).offset(x: offset)
        }
        .overlay(alignment: .leading) {
            HStack(spacing: 6) {
                Spacer(minLength: 0)
                Button(row.state == .running ? L10n.text("切换到窗口") : row.state == .starting ? L10n.text("正在启动") : L10n.text("打开")) {
                    if row.state == .running { model.bringToFront(profile) } else { model.launch(profile) }
                }
                .buttonStyle(.borderedProminent).controlSize(.small)
                .disabled(row.state != .running && !model.canLaunch(profile))
                Menu { rowMenu(row) } label: { Image(systemName: "ellipsis") }
                    .menuIndicator(.hidden).menuStyle(.borderlessButton).fixedSize().accessibilityLabel("更多操作")
            }
            .padding(.trailing, 10).frame(width: actionsWidth, height: CGFloat(rowHeight)).background(background)
            .offset(x: offset + viewport - actionsWidth)
        }
        .overlay(alignment: .bottom) { Divider().allowsHitTesting(false) }
        .onHover { inside in
            if inside { hoveredRow = row.id } else if hoveredRow == row.id { hoveredRow = nil }
        }
        .contextMenu { rowMenu(row) }
    }

    private func rowBackground(checked: Bool, hovered: Bool) -> some View {
        ZStack {
            Color(nsColor: .controlBackgroundColor)
            if checked { Color.accentColor.opacity(0.12) }
            else if hovered { Color.primary.opacity(0.035) }
        }
    }

    private func select(_ id: UUID, among ids: [UUID], checkbox: Bool) {
        let flags = NSEvent.modifierFlags
        model.profileList.select(id, among: ids, extending: flags.contains(.shift),
                                 toggling: flags.contains(.command) || (checkbox && !flags.contains(.shift)))
    }

    @ViewBuilder private func cell(_ column: ProfileListColumn, row: ProfileListRow, ids: [UUID]) -> some View {
        switch column {
        case .name:
            HStack(spacing: 5) {
                Button(row.profile.name) { model.openProfileEditor(row.id) }
                    .buttonStyle(.plain).fontWeight(.semibold).help("编辑环境…")
                editButton(.name, row: row)
                if let failure = model.runnerFailures[row.id] {
                    Button { model.message = failure } label: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }.buttonStyle(.plain).help(failure.title)
                }
            }
        case .group:
            HStack(spacing: 4) {
                Text(row.groupName).lineLimit(1)
                pencil(L10n.text("移动分组"), row: row) {
                    membership = MembershipTarget(profiles: [row.profile], editsGroup: true)
                }
            }
        case .tags:
            Button {
                membership = MembershipTarget(profiles: [row.profile], editsGroup: false)
            } label: {
                HStack(spacing: 4) {
                    if !row.tags.isEmpty {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 3) { ForEach(row.tags) { ProfileTagBadge(tag: $0) } }.fixedSize()
                            HStack(spacing: 3) {
                                ProfileTagBadge(tag: row.tags[0])
                                if row.tags.count > 1 { Text(verbatim: "+\(row.tags.count - 1)").font(.caption) }
                            }
                        }
                    }
                    Image(systemName: "plus.circle").foregroundStyle(Color.accentColor)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel("修改标签").accessibilityValue(row.text(for: .tags))
                .help(row.tags.isEmpty ? L10n.text("添加标签") : row.text(for: .tags))
        case .platform:
            ProfileAccountCell(model: model, profile: row.profile,
                               select: { select(row.id, among: ids, checkbox: false) },
                               edit: { beginAccountEdit(row) })
        case .notes:
            HStack(spacing: 5) {
                Text(row.profile.notes.isEmpty ? "—" : row.profile.notes)
                    .foregroundStyle(.secondary).help(row.profile.notes)
                    .onTapGesture { select(row.id, among: ids, checkbox: false) }
                editButton(.notes, row: row)
            }
        case .outbound:
            HStack(spacing: 5) {
                Text(verbatim: row.lastIP ?? "—").monospacedDigit()
                    .help(row.lastIP ?? L10n.text("暂无出口 IP 记录"))
                    .onTapGesture { select(row.id, among: ids, checkbox: false) }
                pencil(L10n.text("修改代理"), row: row) { beginProxyEdit(row) }
            }
        case .id:
            HStack(spacing: 4) {
                Text(row.id.uuidString.prefix(8)).monospaced().help(row.id.uuidString)
                    .onTapGesture { select(row.id, among: ids, checkbox: false) }
                Button { copyID(row.id) } label: { Image(systemName: "doc.on.doc") }
                    .buttonStyle(.borderless).help("复制环境 ID").accessibilityLabel("复制环境 ID")
            }
        case .state:
            HStack(spacing: 5) {
                Circle().fill(row.state == .running ? Color.green : row.state == .starting ? .orange : .secondary)
                    .frame(width: 6, height: 6)
                Text(row.state.title)
            }.allowsHitTesting(false)
        case .mode: ModeBadge(mode: row.profile.mode).allowsHitTesting(false)
        default:
            Text(row.text(for: column)).foregroundStyle(.secondary).help(row.text(for: column))
                .onTapGesture { select(row.id, among: ids, checkbox: false) }
        }
    }

    private func editButton(_ field: ProfileQuickField, row: ProfileListRow) -> some View {
        let title = field == .name ? L10n.text("修改名称") : L10n.text("修改备注")
        return pencil(title, row: row) { beginQuickEdit(field, row: row) }
    }

    private func pencil(_ title: String, row: ProfileListRow, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "square.and.pencil").frame(width: 19, height: 20)
        }
            .buttonStyle(.borderless).help(title).accessibilityLabel(title)
            .opacity(hoveredRow == row.id || model.profileList.checked.contains(row.id) ? 1 : 0)
    }

    private func beginQuickEdit(_ field: ProfileQuickField, row: ProfileListRow) {
        if model.hasPendingEdits(row.id) { model.openProfileEditor(row.id, focusing: field) }
        else { quickEdit = QuickEditTarget(profile: row.profile, field: field) }
    }

    private func beginProxyEdit(_ row: ProfileListRow) {
        if model.hasPendingEdits(row.id) { model.openProfileNetworkEditor(row.id) }
        else { proxyEdit = row.profile }
    }

    private func beginAccountEdit(_ row: ProfileListRow) {
        if model.hasPendingEdits(row.id) {
            model.openProfileEditor(row.id)
            model.profileEditorFocus = .accounts
        } else { accountEdit = row.profile }
    }

    private func copyID(_ id: UUID) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(id.uuidString, forType: .string)
    }

    @ViewBuilder private func rowMenu(_ row: ProfileListRow) -> some View {
        let profile = row.profile
        let busy = row.state != .stopped || model.purging.contains(row.id) || model.deletingProfiles.contains(row.id)
        Button("编辑环境…") { model.openProfileEditor(row.id) }
        Button("修改名称") { beginQuickEdit(.name, row: row) }
        Button("修改备注") { beginQuickEdit(.notes, row: row) }
        Button("修改代理") { beginProxyEdit(row) }
        Button("修改账号") { beginAccountEdit(row) }
        Button("移动分组") { membership = MembershipTarget(profiles: [profile], editsGroup: true) }
        Button("修改标签") { membership = MembershipTarget(profiles: [profile], editsGroup: false) }
        Button("导出") { exportTarget = ProfileExportTarget(rows: [row]) }
        Button("复制环境 ID") { copyID(row.id) }
        Divider()
        Button("复制环境") { _ = model.duplicate(profile) }.disabled(model.hasPendingEdits(row.id))
        if row.state == .running { Button("结束运行") { model.stop(profile) } }
        Divider()
        Button("导入 Cookie…") { model.sheet = .importCookies(profile) }.disabled(busy || profile.mode == .ephemeral)
        Button("清理沙盒数据…") { model.confirmation = .purgeProfile(profile) }.disabled(busy || profile.mode == .ephemeral)
        Button("删除环境…", role: .destructive) { model.confirmation = .deleteProfile(profile) }.disabled(busy)
    }
}
