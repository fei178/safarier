import SafarierCore
import SwiftUI

enum ProfileFilterField: CaseIterable {
    case name, number, notes, id, outbound, state, mode, group, tags, platform

    var column: ProfileListColumn {
        switch self {
        case .group: return .group
        case .tags: return .tags
        case .platform: return .platform
        case .number: return .number
        case .name: return .name
        case .notes: return .notes
        case .id: return .id
        case .outbound: return .outbound
        case .state: return .state
        case .mode: return .mode
        }
    }
}

enum ProfileFilterComparison: CaseIterable {
    case contains, equals

    var title: String {
        switch self {
        case .contains: return L10n.text("包含")
        case .equals: return L10n.text("等于")
        }
    }
}

struct ProfileFilterCondition: Identifiable, Equatable {
    let id = UUID()
    var field = ProfileFilterField.name
    var comparison = ProfileFilterComparison.contains
    var text = ""
    var state = RunState.stopped
    var mode = ProfileMode.persistent

    var isComplete: Bool {
        field == .mode || field == .state || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var description: String {
        let value: String
        switch field {
        case .state: value = state.title
        case .mode: value = DisplayText.mode(mode)
        default: value = text
        }
        return [field.column.title, operatorTitle, value].joined(separator: " ")
    }

    var operatorTitle: String {
        (field == .mode || field == .state ? ProfileFilterComparison.equals : comparison).title
    }

    func matches(_ row: ProfileListRow) -> Bool {
        switch field {
        case .state: return row.state == state
        case .mode: return row.profile.mode == mode
        case .tags where comparison == .equals:
            let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return row.tags.contains { $0.name.localizedCaseInsensitiveCompare(query) == .orderedSame }
        default:
            let value = row.text(for: field.column)
            let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
            switch comparison {
            case .contains: return value.localizedCaseInsensitiveContains(query)
            case .equals: return value.localizedCaseInsensitiveCompare(query) == .orderedSame
            }
        }
    }
}

struct ProfileListFilterEditor: View {
    @Binding var conditions: [ProfileFilterCondition]
    @State private var draft: [ProfileFilterCondition]
    @Environment(\.dismiss) private var dismiss

    init(conditions: Binding<[ProfileFilterCondition]>) {
        _conditions = conditions
        let current = conditions.wrappedValue
        _draft = State(initialValue: current.isEmpty ? [ProfileFilterCondition()] : current)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("组合筛选").font(.headline)
            Text("同时满足以下条件").font(.callout).foregroundStyle(.secondary)
            ScrollView {
                VStack(spacing: 8) {
                    ForEach($draft) { $condition in
                        HStack(spacing: 7) {
                            Picker("筛选字段", selection: $condition.field) {
                                ForEach(ProfileFilterField.allCases, id: \.self) { field in
                                    Text(field.column.title).tag(field)
                                }
                            }.labelsHidden().frame(width: 92)
                            if condition.field == .state || condition.field == .mode {
                                Text(ProfileFilterComparison.equals.title).frame(width: 64)
                                if condition.field == .state {
                                    Picker("状态", selection: $condition.state) {
                                        ForEach(RunState.allCases, id: \.self) { Text($0.title).tag($0) }
                                    }.labelsHidden()
                                } else {
                                    Picker("沙盒模式", selection: $condition.mode) {
                                        ForEach(ProfileMode.allCases, id: \.self) { Text(DisplayText.mode($0)).tag($0) }
                                    }.labelsHidden()
                                }
                            } else {
                                Picker("匹配方式", selection: $condition.comparison) {
                                    ForEach(ProfileFilterComparison.allCases, id: \.self) { Text($0.title).tag($0) }
                                }.labelsHidden().frame(width: 64)
                                TextField("筛选值", text: $condition.text)
                            }
                            Spacer(minLength: 0)
                            Button {
                                draft.removeAll { $0.id == condition.id }
                            } label: {
                                Image(systemName: "minus.circle")
                            }.buttonStyle(.borderless).accessibilityLabel("移除条件")
                        }
                    }
                }
            }.frame(height: min(220, CGFloat(max(1, draft.count)) * 35))
            Button { draft.append(ProfileFilterCondition()) } label: { Label("添加条件", systemImage: "plus") }
            Divider()
            HStack {
                Button("清除条件") { conditions.removeAll(); dismiss() }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("应用") { conditions = draft; dismiss() }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(draft.contains { !$0.isComplete })
            }
        }.padding(16).frame(width: 426)
    }
}
