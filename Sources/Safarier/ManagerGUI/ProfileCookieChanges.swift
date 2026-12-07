import Foundation
import SafarierCore
import SafarierWebKit

/// WebKit 以名称、域名和路径标识 Cookie；保留原对象的属性供只修改值时使用。
struct ProfileCookie: Identifiable, Equatable {
    struct ID: Hashable {
        let name: String
        let domain: String
        let path: String
    }

    let cookie: HTTPCookie
    var id: ID { ID(name: cookie.name, domain: cookie.domain.lowercased(), path: cookie.path) }

    static func == (lhs: Self, rhs: Self) -> Bool {
        let a = lhs.cookie, b = rhs.cookie
        return lhs.id == rhs.id && a.value == b.value && a.isHTTPOnly == b.isHTTPOnly
            && a.isSecure == b.isSecure && a.isSessionOnly == b.isSessionOnly
            && a.expiresDate.map { Int($0.timeIntervalSince1970) } == b.expiresDate.map { Int($0.timeIntervalSince1970) }
            && a.sameSitePolicy == b.sameSitePolicy && a.version == b.version && a.portList == b.portList
    }

    func replacingValue(_ value: String) throws -> Self {
        var properties = cookie.properties ?? [:]
        properties[.value] = value
        guard let updated = HTTPCookie(properties: properties) else { throw ProfileCookieError.invalid }
        return Self(cookie: updated)
    }

    var importObject: [String: Any] {
        var item: [String: Any] = ["name": cookie.name, "value": cookie.value, "path": cookie.path,
                                   "domain": cookie.domain, "secure": cookie.isSecure, "httpOnly": cookie.isHTTPOnly,
                                   "session": cookie.isSessionOnly]
        if let expires = cookie.expiresDate { item["expirationDate"] = expires.timeIntervalSince1970 }
        if let policy = cookie.sameSitePolicy { item["sameSite"] = policy.rawValue }
        return item
    }

    static func map(_ cookies: [HTTPCookie]) -> [ID: Self] {
        var values: [ID: Self] = [:]
        for cookie in cookies {
            let entry = Self(cookie: cookie)
            values[entry.id] = entry
        }
        return values
    }
}

enum ProfileCookieError: LocalizedError {
    case unavailable, conflict, invalid, writeFailed, rollbackFailed

    var errorDescription: String? {
        switch self {
        case .unavailable: return L10n.text("请先停止环境，再管理 Cookie。")
        case .conflict: return L10n.text("要修改的 Cookie 已发生变化，请重新读取 Cookie 后再编辑。")
        case .invalid: return L10n.text("Cookie 无效，请检查名称、域名、路径和值。")
        case .writeFailed: return L10n.text("WebKit 未能保存 Cookie，请检查域名、有效期和安全属性。")
        case .rollbackFailed: return L10n.text("Cookie 恢复失败，请重新读取并核对当前数据。")
        }
    }
}

struct ProfileCookieSnapshot {
    var stored: [ProfileCookie.ID: ProfileCookie] = [:]
    var pending: [ProfileCookie.ID: ProfileCookie] = [:]
    var pendingFile: PendingCookieImport?
    var effective: [ProfileCookie.ID: ProfileCookie] { stored.merging(pending) { _, queued in queued } }

    func encodedPending() throws -> PendingCookieImport? {
        guard !pending.isEmpty else { return nil }
        let json = try JSONSerialization.data(withJSONObject: pending.values.map(\.importObject), options: [.sortedKeys])
        return PendingCookieImport(raw: String(decoding: json, as: UTF8.self), targetDomain: "")
    }
}

struct ProfileCookieDraft {
    let baseline: ProfileCookieSnapshot
    var entries: [ProfileCookie.ID: ProfileCookie]

    init(_ snapshot: ProfileCookieSnapshot = .init()) {
        baseline = snapshot
        entries = snapshot.effective
    }

    mutating func merge(_ cookies: [HTTPCookie]) {
        entries.merge(ProfileCookie.map(cookies)) { _, new in new }
    }

    var changed: Set<ProfileCookie.ID> {
        let old = baseline.effective
        return Set(entries.keys).union(old.keys).filter { entries[$0] != old[$0] }
    }

    func applying(to latest: ProfileCookieSnapshot, mode: ProfileMode) throws -> ProfileCookieSnapshot {
        var result = latest
        for id in changed {
            guard baseline.stored[id] == latest.stored[id], baseline.pending[id] == latest.pending[id] else {
                throw ProfileCookieError.conflict
            }
            if entries[id] == nil {
                result.stored[id] = nil
                result.pending[id] = nil
            } else if entries[id]?.cookie.isSessionOnly == true {
                // 管理器的 WebKit 会话在 Runner 启动前结束，下一次启动时再写入会话 Cookie。
                result.stored[id] = nil
                result.pending[id] = entries[id]
            } else if latest.pending[id] != nil || mode == .ephemeral || (latest.pendingFile != nil && latest.stored[id] == nil) {
                result.pending[id] = entries[id]
            } else {
                result.stored[id] = entries[id]
            }
        }
        return result
    }
}

extension ManagerModel {
    func cookieLock(for profile: Profile) throws -> ProfileLock {
        guard runState(profile.id) == .stopped, !purging.contains(profile.id) else { throw ProfileCookieError.unavailable }
        do {
            return try ProfileLock.acquire(profileID: profile.id, in: workspace.locksDirectory)
        } catch ProfileLockError.alreadyRunning {
            throw ProfileCookieError.unavailable
        }
    }

    func loadCookies(for profile: Profile) async throws -> ProfileCookieSnapshot {
        let lock = try cookieLock(for: profile)
        defer { lock.release() }
        return try await readCookieSnapshot(profile)
    }

    private func readCookieSnapshot(_ profile: Profile) async throws -> ProfileCookieSnapshot {
        guard try workspace.profiles.record(id: profile.id) != nil else { throw RepositoryError.notFound(profile.id) }
        var snapshot = ProfileCookieSnapshot()
        if let file = try workspace.pendingCookieImports.load(for: profile.id) {
            snapshot.pendingFile = file
            snapshot.pending = ProfileCookie.map(try CookieImportParser.parse(file.raw, defaultDomain: file.targetDomain).cookies)
        }
        if profile.mode == .persistent {
            let stores = DataStoreManager()
            // 尚未启动的环境可以只有首次导入文件。查看表单时不为它创建空沙盒。
            if await stores.persistentIdentifiers().contains(profile.id) {
                snapshot.stored = ProfileCookie.map(await stores.cookies(for: profile.id))
            }
        }
        return snapshot
    }

    func saveWithCookies(_ draft: ProfileCookieDraft, for profile: Profile, saveMetadata: () async throws -> Void) async throws {
        let lock = try cookieLock(for: profile)
        defer { lock.release() }
        let current = try await readCookieSnapshot(profile)
        let updated = try draft.applying(to: current, mode: profile.mode)
        let changed = draft.changed
        let storedEdits = changed.filter { current.stored[$0] != updated.stored[$0] }
        let pendingChanged = current.pending != updated.pending
        let files = workspace.pendingCookieImports
        var shouldRestoreStored = !storedEdits.isEmpty

        // 先准备待导入文件，再写入并回读 WebKit；环境验证或元数据写入失败时精确恢复改过的键。
        func writePending(_ file: PendingCookieImport?) throws {
            if let file { try files.stage(file, for: profile.id) }
            else { try files.remove(for: profile.id) }
        }
        if pendingChanged { try writePending(updated.encodedPending()) }
        do {
            if !storedEdits.isEmpty {
                try await writeCookies(from: current, to: updated, ids: storedEdits, profileID: profile.id)
            }
            try await saveMetadata()
        } catch {
            let originalError = error
            // 缺少冲刷接口或签名不符时，前置检查已经拒绝调用，尚未修改存储。
            if let failure = error as? SPICallFailure, failure.isUnsupported { shouldRestoreStored = false }
            var failed = false
            if pendingChanged {
                do { try writePending(current.pendingFile) } catch { failed = true }
            }
            if shouldRestoreStored {
                do { try await writeCookies(from: updated, to: current, ids: storedEdits, profileID: profile.id) }
                catch { failed = true }
            }
            if failed { throw ProfileCookieError.rollbackFailed }
            if originalError is SPICallFailure { throw ProfileCookieError.writeFailed }
            throw originalError
        }
    }

    private func writeCookies(from old: ProfileCookieSnapshot, to new: ProfileCookieSnapshot,
                              ids: Set<ProfileCookie.ID>, profileID: UUID) async throws {
        let remove = ids.compactMap { new.stored[$0] == nil ? old.stored[$0]?.cookie : nil }
        let set = ids.compactMap { new.stored[$0]?.cookie }
        let readback = try await DataStoreManager().applyCookies(removing: remove, setting: set, for: profileID)
        let verified = ProfileCookie.map(readback)
        guard ids.allSatisfy({ new.stored[$0] == verified[$0] }) else { throw ProfileCookieError.writeFailed }
    }
}
