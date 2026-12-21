import Foundation
import Security

/// 凭据存储抽象。账号、2FA 和代理密码与 profile/proxy 元数据分开保存。
public protocol CredentialStore: Sendable {
    func password(forKey key: String) throws -> String?
    func setPassword(_ password: String, forKey key: String) throws
    /// key 不存在时不报错。
    func removePassword(forKey key: String) throws
}

public extension CredentialStore {
    /// 界面预览不阻塞建窗，切换记录或关闭表单后不再使用读取结果。
    func previewPassword(forKey key: String) async throws -> String? {
        let value = try await Task.detached(priority: .userInitiated) {
            try self.password(forKey: key)
        }.value
        try Task.checkCancellation()
        return value
    }
}

protocol InsertIfMissingCredentialStore {
    func insertPasswordIfMissing(_ password: String, forKey key: String) throws
}

/// 供 Runner 启动快照和测试使用的进程内字典，不接触系统 Keychain。
public final class InMemoryCredentialStore: CredentialStore, @unchecked Sendable {
    private var storage: [String: String] = [:]
    private let lock = NSLock()

    public init() {}

    public func password(forKey key: String) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        return storage[key]
    }

    public func setPassword(_ password: String, forKey key: String) throws {
        lock.lock()
        defer { lock.unlock() }
        storage[key] = password
    }

    public func removePassword(forKey key: String) throws {
        lock.lock()
        defer { lock.unlock() }
        storage[key] = nil
    }
}

/// 基于 macOS Keychain 的 generic password 实现。
public struct KeychainCredentialStore: CredentialStore, InsertIfMissingCredentialStore {
    // 登录钥匙串的弹窗策略属于整个进程。用户授权期间，其他实例不得并发读写。
    private static let access = NSRecursiveLock()
    private let service: String
    private let deviceOnly: Bool

    public init(service: String = "app.safarier.proxy", deviceOnly: Bool = false) {
        self.service = service
        self.deviceOnly = deviceOnly
    }

    public func password(forKey key: String) throws -> String? {
        Self.access.lock()
        defer { Self.access.unlock() }
        var query = baseQuery(forKey: key)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw CredentialStoreError.keychain(status)
        }
        guard let data = item as? Data, let password = String(data: data, encoding: .utf8) else {
            throw CredentialStoreError.keychain(errSecDecode)
        }
        return password
    }

    public func setPassword(_ password: String, forKey key: String) throws {
        Self.access.lock()
        defer { Self.access.unlock() }
        let query = baseQuery(forKey: key)
        let data = Data(password.utf8)

        var updateAttributes: [String: Any] = [kSecValueData as String: data]
        if deviceOnly {
            updateAttributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        }
        let updateStatus = SecItemUpdate(query as CFDictionary, updateAttributes as CFDictionary)
        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            if deviceOnly {
                addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            }
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw CredentialStoreError.keychain(addStatus)
            }
            return
        }
        guard updateStatus == errSecSuccess else {
            throw CredentialStoreError.keychain(updateStatus)
        }
    }

    public func removePassword(forKey key: String) throws {
        Self.access.lock()
        defer { Self.access.unlock() }
        let status = SecItemDelete(baseQuery(forKey: key) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw CredentialStoreError.keychain(status)
        }
    }

    /// 首次启动时，管理器和 CLI 同时创建身份也只保留第一份。
    func insertPasswordIfMissing(_ password: String, forKey key: String) throws {
        Self.access.lock()
        defer { Self.access.unlock() }
        var query = baseQuery(forKey: key)
        query[kSecValueData as String] = Data(password.utf8)
        if deviceOnly {
            query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        }
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess || status == errSecDuplicateItem else {
            throw CredentialStoreError.keychain(status)
        }
    }

    private func baseQuery(forKey key: String) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        if deviceOnly {
            query[kSecUseDataProtectionKeychain as String] = true
        }
        return query
    }
}

/// Local app credentials stay readable in the manager and Runner without a per-read Keychain dialog.
/// Existing Keychain values are copied on first read; new values go straight to the private workspace file.
public struct WorkspaceCredentialStore: CredentialStore {
    private let local: FileCredentialStore
    private let legacy: any CredentialStore

    public init(fileURL: URL) {
        self.init(fileURL: fileURL, legacy: KeychainCredentialStore())
    }

    init(fileURL: URL, legacy: any CredentialStore) {
        self.local = FileCredentialStore(fileURL: fileURL)
        self.legacy = legacy
    }

    public func password(forKey key: String) throws -> String? {
        let state = try local.storedState(forKey: key)
        if state.isKnown { return state.password }
        guard let password = try legacy.password(forKey: key) else { return nil }
        _ = try local.cacheLegacyPasswordIfMissing(password, forKey: key)
        return try local.password(forKey: key)
    }

    public func setPassword(_ password: String, forKey key: String) throws {
        try local.setPassword(password, forKey: key)
    }

    public func removePassword(forKey key: String) throws {
        try local.removePassword(forKey: key)
        try? legacy.removePassword(forKey: key)
    }

    /// Copies an existing value only when the local file has no saved or removed entry.
    func migrateLegacyCredential(forKey key: String) throws -> Bool {
        let state = try local.storedState(forKey: key)
        guard !state.isKnown, let password = try legacy.password(forKey: key) else { return false }
        return try local.cacheLegacyPasswordIfMissing(password, forKey: key)
    }
}

public enum CredentialStoreError: Error, Equatable {
    case keychain(OSStatus)

    public var accessDenied: Bool {
        switch self {
        case .keychain(errSecAuthFailed), .keychain(errSecInteractionNotAllowed), .keychain(errSecUserCanceled): return true
        default: return false
        }
    }
}
