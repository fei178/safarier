import Foundation

public struct ProfileGroup: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var name: String
    public var notes: String
    public let createdAt: Date
    public var isPinned: Bool

    public init(id: UUID = UUID(), name: String, notes: String = "", createdAt: Date = Date(), isPinned: Bool = false) {
        self.id = id
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.notes = notes
        self.createdAt = createdAt
        self.isPinned = isPinned
    }
}

public enum ProfileTagColor: String, Codable, CaseIterable, Sendable {
    case blue, sky, teal, lime, yellow, orange, red, purple
}

public struct ProfileTag: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var name: String
    public var color: ProfileTagColor

    public init(id: UUID = UUID(), name: String, color: ProfileTagColor = .sky) {
        self.id = id
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.color = color
    }
}

public struct ProfileOrganization: Codable, Equatable, Sendable {
    public var groups: [ProfileGroup]
    public var tags: [ProfileTag]

    public init(groups: [ProfileGroup] = [], tags: [ProfileTag] = []) {
        self.groups = groups
        self.tags = tags
    }

    func validate(profiles: [Profile]) throws {
        for names in [groups.map(\.name), tags.map(\.name)] {
            guard names.allSatisfy({ !$0.isEmpty && $0 == $0.trimmingCharacters(in: .whitespacesAndNewlines) }) else {
                throw OrganizationError.emptyName
            }
            guard Set(names.map { $0.lowercased() }).count == names.count else { throw OrganizationError.duplicateName }
        }
        guard !groups.contains(where: { $0.name == "未分组" || $0.name.caseInsensitiveCompare("Ungrouped") == .orderedSame }) else {
            throw OrganizationError.duplicateName
        }
        guard groups.allSatisfy({ $0.name.count <= 30 && $0.notes.count <= 200 }) else { throw OrganizationError.groupLength }
        let groupIDs = Set(groups.map(\.id))
        let tagIDs = Set(tags.map(\.id))
        guard groupIDs.count == groups.count, tagIDs.count == tags.count,
              profiles.allSatisfy({ profile in
                  (profile.groupID.map(groupIDs.contains) ?? true) &&
                  Set(profile.tagIDs).count == profile.tagIDs.count && Set(profile.tagIDs).isSubset(of: tagIDs)
              }) else { throw OrganizationError.changed }
    }


}

public enum OrganizationError: LocalizedError {
    case emptyName, duplicateName, groupLength, changed
    public var errorDescription: String? {
        switch self {
        case .emptyName: return L10n.text("请输入名称。")
        case .duplicateName: return L10n.text("名称已存在，请使用其他名称。")
        case .groupLength: return L10n.text("分组名称最多 30 字，备注最多 200 字。")
        case .changed: return L10n.text("分组或标签已更改，请重新选择。")
        }
    }
}

public extension RecordRepository where Record == Profile {
    /// 成员关系和目录共用 profiles.json 的文件锁，一次原子替换。
    private func editOrganization(secrets: [UUID: String] = [:], credentials: any CredentialStore = KeychainCredentialStore(),
                                  _ body: (inout ProfileOrganization, inout [Profile]) throws -> Void) throws {
        try mutateDocument(secrets: secrets, credentials: credentials) { document in
            var catalog = document.organization ?? .init()
            try body(&catalog, &document.records)
            document.organization = catalog
        }
    }

    /// 表单内创建的选项随环境一起提交，失败时整份回滚。
    func saveProfiles(_ profiles: [Profile], replacing expected: Profile? = nil, creating additions: ProfileOrganization,
                      accountSecrets: [UUID: String] = [:], credentials: any CredentialStore = KeychainCredentialStore()) throws {
        for profile in profiles { try profile.validate() }
        try editOrganization(secrets: accountSecrets, credentials: credentials) { catalog, records in
            catalog.groups.append(contentsOf: additions.groups)
            catalog.tags.append(contentsOf: additions.tags)
            if let expected {
                guard profiles.count == 1, profiles[0].id == expected.id,
                      let index = records.firstIndex(of: expected) else { throw OrganizationError.changed }
                records[index] = profiles[0]
            } else {
                var ids = Set(records.map(\.id))
                for profile in profiles {
                    guard ids.insert(profile.id).inserted else { throw RepositoryError.duplicateID(profile.id) }
                }
                records.append(contentsOf: profiles)
            }
        }
    }
}

public enum ProfileMembershipChange {
    case move(UUID?)
    case setTags([UUID])
    case addTags([UUID])
    case removeTags([UUID])
}

public extension RecordRepository where Record == Profile {
    func changeMembership(of originals: [Profile], to change: ProfileMembershipChange,
                          creating additions: ProfileOrganization = .init()) throws {
        var expected: [UUID: Profile] = [:]
        for profile in originals { expected[profile.id] = profile }
        try editOrganization { catalog, profiles in
            catalog.groups.append(contentsOf: additions.groups)
            catalog.tags.append(contentsOf: additions.tags)
            let indices = profiles.indices.filter { expected[profiles[$0].id] != nil }
            guard indices.count == expected.count else { throw OrganizationError.changed }
            for index in indices {
                let original = expected[profiles[index].id]
                switch change {
                case .move(let group):
                    guard profiles[index].groupID == original?.groupID else { throw OrganizationError.changed }
                    profiles[index].groupID = group
                case .setTags(let tags):
                    guard profiles[index].tagIDs == original?.tagIDs else { throw OrganizationError.changed }
                    profiles[index].tagIDs = tags
                case .addTags(let tags):
                    let existing = Set(profiles[index].tagIDs)
                    profiles[index].tagIDs += tags.filter { !existing.contains($0) }
                case .removeTags(let tags):
                    profiles[index].tagIDs.removeAll { tags.contains($0) }
                }
            }
        }
    }

    func saveGroup(_ group: ProfileGroup, replacing original: ProfileGroup?) throws {
        try editOrganization { catalog, _ in
            if let original {
                guard let index = catalog.groups.firstIndex(of: original), original.id == group.id else { throw OrganizationError.changed }
                catalog.groups[index] = group
            } else { catalog.groups.append(group) }
        }
    }

    func removeGroups(_ groups: [ProfileGroup], movingMembersTo destination: UUID? = nil) throws {
        let ids = Set(groups.map(\.id))
        try editOrganization { catalog, profiles in
            guard groups.allSatisfy(catalog.groups.contains), destination.map({ !ids.contains($0) }) ?? true,
                  destination.map({ id in catalog.groups.contains { $0.id == id } }) ?? true else { throw OrganizationError.changed }
            catalog.groups.removeAll { ids.contains($0.id) }
            for i in profiles.indices {
                if let group = profiles[i].groupID, ids.contains(group) { profiles[i].groupID = destination }
            }
        }
    }

    func saveTag(_ tag: ProfileTag, replacing original: ProfileTag?) throws {
        try editOrganization { catalog, _ in
            if let original {
                guard let index = catalog.tags.firstIndex(of: original), original.id == tag.id else { throw OrganizationError.changed }
                catalog.tags[index] = tag
            } else { catalog.tags.append(tag) }
        }
    }

    func removeTag(_ tag: ProfileTag) throws {
        try editOrganization { catalog, profiles in
            guard let index = catalog.tags.firstIndex(of: tag) else { throw OrganizationError.changed }
            catalog.tags.remove(at: index)
            for i in profiles.indices { profiles[i].tagIDs.removeAll { $0 == tag.id } }
        }
    }
}
