import SwiftUI

/// 普通输入行和 Cookie、启动页签等复合输入都放在同一滚动容器内。
struct ProfileFormSection<Content: View, Header: View, Footer: View>: View {
    @ViewBuilder var content: Content
    @ViewBuilder var header: Header
    @ViewBuilder var footer: Footer

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header.font(.headline)
            VStack(alignment: .leading, spacing: 12) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
            footer.font(.caption).foregroundStyle(.secondary)
        }
        .padding(16)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))
    }
}

/// 标签与输入控件分栏对齐。
struct ProfileFormRow<Content: View>: View {
    let title: LocalizedStringKey
    @ViewBuilder var content: Content

    init(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title).foregroundStyle(.secondary).frame(width: 86, alignment: .leading)
            content.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct EditorSectionFrames: PreferenceKey {
    static let defaultValue: [ProfileEditorSection: CGRect] = [:]
    static func reduce(value: inout [ProfileEditorSection: CGRect], nextValue: () -> [ProfileEditorSection: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

extension View {
    func editorSection(_ section: ProfileEditorSection) -> some View {
        background(GeometryReader { geometry in
            Color.clear.preference(key: EditorSectionFrames.self, value: [section: geometry.frame(in: .named("profileForm"))])
        }).id(section)
    }

    func trackEditorSection(height: CGFloat, active: Binding<ProfileEditorSection>) -> some View {
        onPreferenceChange(EditorSectionFrames.self) { frames in
            guard !frames.isEmpty else { return }
            let section = ProfileEditorSection.allCases.last { (frames[$0]?.minY ?? .infinity) <= 18 }
            // 最后一节可能比窗口短，滑到底时标题仍到不了顶部。
            if let last = frames[.tabs], last.maxY <= height {
                active.wrappedValue = .tabs
            } else {
                active.wrappedValue = section ?? .basics
            }
        }
    }
}

struct ProfileChoice<ID: Hashable>: Identifiable {
    let id: ID
    let title: String
    var detail = ""
}

struct ProfileChoicePicker<ID: Hashable>: View {
    let title: String
    let choices: [ProfileChoice<ID>]
    let selection: ID?
    var placeholder: String?
    var showsSelection = true
    var clearSelection: (() -> Void)?
    let select: (ID) -> Void

    @State private var isPresented = false
    @State private var query = ""
    @State private var highlighted: ID?
    @FocusState private var searchFocused: Bool

    private var matches: [ProfileChoice<ID>] {
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return choices }
        return choices.filter { $0.title.localizedCaseInsensitiveContains(keyword) || $0.detail.localizedCaseInsensitiveContains(keyword) }
    }

    var body: some View {
        Button {
            query = ""
            highlighted = selection ?? choices.first?.id
            isPresented = true
        } label: {
            HStack {
                if showsSelection {
                    Text(choices.first { $0.id == selection }?.title ?? placeholder ?? title)
                        .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 5)
                    Image(systemName: "chevron.up.chevron.down").font(.caption)
                } else {
                    Image(systemName: "globe")
                }
            }.contentShape(Rectangle())
        }
        .accessibilityLabel(title)
        .accessibilityValue(choices.first { $0.id == selection }?.title ?? "")
        .popover(isPresented: $isPresented) {
            let rows = matches
            VStack(spacing: 0) {
                TextField("搜索", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .focused($searchFocused)
                    .onSubmit {
                        if let highlighted, rows.contains(where: { $0.id == highlighted }) { choose(highlighted) }
                    }
                    .onKeyPress(.downArrow) { move(in: rows, by: 1); return .handled }
                    .onKeyPress(.upArrow) { move(in: rows, by: -1); return .handled }
                    .padding(8)
                if let clearSelection, selection != nil {
                    Button("清除选择") {
                        clearSelection()
                        isPresented = false
                    }
                    .buttonStyle(.borderless)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10).padding(.bottom, 6)
                }
                Divider()
                if rows.isEmpty {
                    ContentUnavailableView { Label("没有匹配项", systemImage: "magnifyingglass") }
                } else {
                    ScrollViewReader { reader in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 0) {
                                ForEach(rows) { option in
                                    Button { choose(option.id) } label: {
                                        HStack {
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(option.title)
                                                if !option.detail.isEmpty { Text(option.detail).font(.caption).foregroundStyle(.secondary) }
                                            }
                                            Spacer()
                                            if selection == option.id { Image(systemName: "checkmark").foregroundStyle(Color.accentColor) }
                                        }.padding(7)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .background(highlighted == option.id ? Color.accentColor.opacity(0.12) : .clear)
                                        .contentShape(Rectangle())
                                    }.buttonStyle(.plain).id(option.id)
                                }
                            }.padding(4)
                        }.onChange(of: highlighted, initial: true) {
                            if let highlighted { reader.scrollTo(highlighted) }
                        }
                    }
                }
            }
            .frame(width: 310, height: 275)
            .onChange(of: query) { highlighted = matches.first?.id }
            .onAppear { searchFocused = true }
            .onExitCommand { isPresented = false }
        }
    }

    private func choose(_ id: ID) {
        select(id)
        isPresented = false
    }

    private func move(in rows: [ProfileChoice<ID>], by offset: Int) {
        guard !rows.isEmpty else { return }
        let index = highlighted.flatMap { id in rows.firstIndex { $0.id == id } } ?? 0
        highlighted = rows[max(0, min(rows.count - 1, index + offset))].id
    }
}

struct ProfileFormHelp: View {
    let text: String
    @State private var expanded = false

    var body: some View {
        DisclosureGroup("设置说明", isExpanded: $expanded) {
            Text(text).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
        }
    }
}

struct ProfileConfirmStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.fontWeight(.semibold).foregroundStyle(.white)
            .frame(width: 92, height: 40)
            .background(Color.accentColor.opacity(configuration.isPressed ? 0.8 : 1), in: RoundedRectangle(cornerRadius: 8))
    }
}
