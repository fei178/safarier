import Foundation
import Darwin

/// 可落盘、可校验的记录。
public protocol ValidatableRecord: Codable, Identifiable, Sendable where ID == UUID {
    func validate() throws
}

extension Profile: ValidatableRecord {}
extension ProxySettings: ValidatableRecord {}

public enum RepositoryError: Error, Equatable {
    case duplicateID(UUID)
    case notFound(UUID)
}

/// 基于 `JSONDocumentStore` 的通用 CRUD。每次操作都 load → 改 → save，不做缓存。
public final class RecordRepository<Record: ValidatableRecord>: @unchecked Sendable {
    private let store: JSONDocumentStore<Record>
    private let lock = NSLock()

    public init(store: JSONDocumentStore<Record>) {
        self.store = store
    }

    /// 保持文件里的顺序。
    public func all() throws -> [Record] {
        try locked { try store.load() }
    }

    public func record(id: UUID) throws -> Record? {
        try locked { try store.load().first { $0.id == id } }
    }

    /// `check` 在文件锁内拿到写入前的全部记录，用于跨记录的约束；抛错时不写入。
    public func insert(_ record: Record, check: ([Record]) throws -> Void = { _ in }) throws {
        try record.validate()
        try mutate { records in
            guard !records.contains(where: { $0.id == record.id }) else {
                throw RepositoryError.duplicateID(record.id)
            }
            try check(records)
            records.append(record)
        }
    }

    /// 批量创建共用一次文件锁和原子替换；任一记录无效时整组都不写入。
    public func insert(contentsOf additions: [Record]) throws {
        guard !additions.isEmpty else { return }
        for record in additions { try record.validate() }
        try mutate { records in
            var ids = Set(records.map(\.id))
            for record in additions {
                guard ids.insert(record.id).inserted else { throw RepositoryError.duplicateID(record.id) }
            }
            records.append(contentsOf: additions)
        }
    }

    public func update(_ record: Record, check: ([Record]) throws -> Void = { _ in }) throws {
        try record.validate()
        try mutate { records in
            guard let index = records.firstIndex(where: { $0.id == record.id }) else {
                throw RepositoryError.notFound(record.id)
            }
            try check(records)
            records[index] = record
        }
    }

    /// 在同一把文件锁内按 ID 读取最新记录、执行局部修改、校验并保存；修改或校验失败不写回。
    @discardableResult
    public func mutate<T>(id: UUID, accountSecrets: [UUID: String] = [:], credentials: any CredentialStore = KeychainCredentialStore(),
                          _ body: (inout Record) throws -> T) throws -> T {
        try mutateDocument(secrets: accountSecrets, credentials: credentials) { document in
            guard let index = document.records.firstIndex(where: { $0.id == id }) else {
                throw RepositoryError.notFound(id)
            }
            var record = document.records[index]
            let result = try body(&record)
            try record.validate()
            document.records[index] = record
            return result
        }
    }

    @discardableResult
    public func delete(id: UUID, credentials: any CredentialStore = KeychainCredentialStore(),
                       allowingInaccessibleCredentialRemoval: Bool = false,
                       check: ([Record]) throws -> Void = { _ in }) throws -> Record {
        try mutateDocument(credentials: credentials, allowingInaccessibleCredentialRemoval: allowingInaccessibleCredentialRemoval) { document in
            guard let index = document.records.firstIndex(where: { $0.id == id }) else { throw RepositoryError.notFound(id) }
            try check(document.records)
            return document.records.remove(at: index)
        }
    }

    /// 在同一把文件锁内完成读取、修改和保存；修改失败不写回。
    /// JSON 原子替换会改变 inode，因此锁独立文件，且不在解锁后删除它。
    private func mutate<T>(_ body: (inout [Record]) throws -> T) throws -> T {
        try mutateDocument { try body(&$0.records) }
    }

    func mutateDocument<T>(secrets: [UUID: String] = [:], credentials: any CredentialStore = KeychainCredentialStore(),
                           allowingInaccessibleCredentialRemoval: Bool = false,
                           _ body: (inout JSONDocumentStore<Record>.Document) throws -> T) throws -> T {
        try withLockedDocument { original in
            var document = original
            // 旧环境先按原始创建次序补号，即使本次操作是删除也保留已分配的最高号。
            if Record.self == Profile.self, document.profileNumbers == nil, let legacy = document.records as? [Profile] {
                document.profileNumbers = try ProfileNumbers(existing: legacy)
            }
            let result = try body(&document)
            if Record.self == Profile.self, let profiles = document.records as? [Profile] {
                try (document.organization ?? .init()).validate(profiles: profiles)
                try document.profileNumbers?.assign(to: profiles)
                if let lastIPs = document.lastIPs {
                    let ids = Set(profiles.map { $0.id.uuidString })
                    document.lastIPs = lastIPs.filter { ids.contains($0.key) }
                }
            }
            try commitAccounts(from: original.records, to: document.records, secrets: secrets, credentials: credentials,
                               allowingInaccessibleCredentialRemoval: allowingInaccessibleCredentialRemoval) {
                try store.save(document.records, profileNumbers: document.profileNumbers, organization: document.organization, lastIPs: document.lastIPs)
            }
            return result
        }
    }

    func withLockedDocument<T>(_ body: (JSONDocumentStore<Record>.Document) throws -> T) throws -> T {
        try locked {
            let url = store.fileURL.appendingPathExtension("lock")
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let fd = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: url.path]) }
            defer { close(fd) }
            while flock(fd, LOCK_EX) != 0 {
                if errno == EINTR { continue }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: url.path])
            }
            defer { flock(fd, LOCK_UN) }
            return try body(store.loadDocument())
        }
    }

    private static func accountReferences(in records: [Record]) -> Set<UUID> {
        guard let profiles = records as? [Profile] else { return [] }
        return Set(profiles.flatMap { $0.accounts.flatMap { [$0.passwordReference, $0.twoFactorReference].compactMap { $0 } } })
    }

    // 在 profiles.json 文件锁内写新凭据、回收最后一个引用，并在元数据提交失败时回滚。
    private func commitAccounts(from original: [Record], to updated: [Record], secrets: [UUID: String],
                                credentials: any CredentialStore, allowingInaccessibleCredentialRemoval: Bool,
                                write: () throws -> Void) throws {
        let previous = Self.accountReferences(in: original)
        let next = Self.accountReferences(in: updated)
        var inaccessibleRemoved: [String] = []
        // 更新账号时保留不可读但已替换的旧项；环境删除允许在提交后尝试回收。
        func replacedSecret(_ ref: UUID) -> Bool {
            guard let before = original as? [Profile], let after = updated as? [Profile] else { return false }
            return before.contains { profile in
                guard let old = profile.accounts.first(where: { $0.passwordReference == ref || $0.twoFactorReference == ref }),
                      let account = after.first(where: { $0.id == profile.id })?.accounts.first(where: { $0.id == old.id }) else { return false }
                if old.passwordReference == ref, account.password?.isEmpty == false { return true }
                guard let replacement = old.passwordReference == ref ? account.passwordReference : account.twoFactorReference else { return false }
                return secrets[replacement] != nil && !previous.contains(replacement)
            }
        }
        var added: [String] = []
        var removed: [String: String] = [:]
        do {
            for ref in next.subtracting(previous) {
                guard let secret = secrets[ref], !secret.isEmpty else { throw ProfileAccountError.missingSecret }
                let key = ProfilePlatformAccount.credentialKey(for: ref)
                try credentials.setPassword(secret, forKey: key)
                added.append(key)
            }
            for ref in previous.subtracting(next) {
                let key = ProfilePlatformAccount.credentialKey(for: ref)
                let old: String?
                do { old = try credentials.password(forKey: key) }
                catch let error as CredentialStoreError where error.accessDenied && replacedSecret(ref) { continue }
                catch let error as CredentialStoreError where error.accessDenied && allowingInaccessibleCredentialRemoval {
                    inaccessibleRemoved.append(key)
                    continue
                }
                if let old {
                    try credentials.removePassword(forKey: key)
                    removed[key] = old
                }
            }
            try write()
        } catch {
            for key in added { try credentials.removePassword(forKey: key) }
            for (key, value) in removed { try credentials.setPassword(value, forKey: key) }
            throw error
        }
        // The metadata commit succeeded, so an unreadable legacy secret no longer has an owner.
        // WorkspaceCredentialStore records a local tombstone even if the old Keychain item is blocked.
        for key in inaccessibleRemoved { try? credentials.removePassword(forKey: key) }
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}

public typealias ProfileRepository = RecordRepository<Profile>
public typealias ProxyRepository = RecordRepository<ProxySettings>

public extension RecordRepository where Record == Profile {
    /// 配置与编号取自同一份原子快照，避免在 CLI 同时创建环境时读到不同版本。
    func numberedProfiles() throws -> (profiles: [Profile], numbers: ProfileNumbers) {
        try locked {
            let document = try store.loadDocument()
            return (document.records, try document.profileNumbers ?? ProfileNumbers(existing: document.records))
        }
    }

    func recordLastIP(_ ip: String, for id: UUID) throws {
        guard ProxyStringParser.isIPAddress(ip) else { throw URLError(.cannotParseResponse) }
        try mutateDocument { document in
            guard document.records.contains(where: { $0.id == id }) else { throw RepositoryError.notFound(id) }
            document.lastIPs = document.lastIPs ?? [:]
            document.lastIPs?[id.uuidString] = ip
        }
    }

    func organizedProfiles() throws -> (profiles: [Profile], numbers: ProfileNumbers, organization: ProfileOrganization) {
        let snapshot = try profileListSnapshot()
        return (snapshot.profiles, snapshot.numbers, snapshot.organization)
    }

    func profileListSnapshot() throws -> (profiles: [Profile], numbers: ProfileNumbers, organization: ProfileOrganization, lastIPs: [String: String]) {
        try locked {
            let document = try store.loadDocument()
            return (document.records, try document.profileNumbers ?? ProfileNumbers(existing: document.records), document.organization ?? .init(), document.lastIPs ?? [:])
        }
    }

    /// 文件位于 `directory/profiles.json`。
    static func profiles(in directory: URL) -> ProfileRepository {
        RecordRepository(store: JSONDocumentStore<Profile>(
            fileURL: directory.appendingPathComponent("profiles.json"), privateFile: true
        ))
    }
}

public extension RecordRepository where Record == ProxySettings {
    /// 文件位于 `directory/proxies.json`。
    static func proxies(in directory: URL) -> ProxyRepository {
        RecordRepository(store: JSONDocumentStore<ProxySettings>(
            fileURL: directory.appendingPathComponent("proxies.json"), privateFile: true
        ))
    }
}
