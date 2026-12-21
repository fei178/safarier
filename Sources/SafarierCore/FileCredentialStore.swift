import Darwin
import Foundation

/// Stores credentials in a private local file without prompting for Keychain access.
final class FileCredentialStore: CredentialStore, InsertIfMissingCredentialStore, @unchecked Sendable {
    private let fileURL: URL
    private let lockURL: URL

    init(fileURL: URL) {
        self.fileURL = fileURL
        self.lockURL = fileURL.deletingLastPathComponent().appendingPathComponent("credentials.lock")
    }

    func password(forKey key: String) throws -> String? {
        try withLock {
            let document = try load()
            return document.removedKeys.contains(key) ? nil : document.values[key]
        }
    }

    func setPassword(_ password: String, forKey key: String) throws {
        try withLock {
            var document = try load()
            document.values[key] = password
            document.removedKeys.remove(key)
            try save(document)
        }
    }

    func removePassword(forKey key: String) throws {
        try withLock {
            var document = try load()
            document.values[key] = nil
            document.removedKeys.insert(key)
            try save(document)
        }
    }

    func insertPasswordIfMissing(_ password: String, forKey key: String) throws {
        try withLock {
            var document = try load()
            guard document.values[key] == nil || document.removedKeys.contains(key) else { return }
            document.values[key] = password
            document.removedKeys.remove(key)
            try save(document)
        }
    }

    func storedState(forKey key: String) throws -> (isKnown: Bool, password: String?) {
        try withLock {
            let document = try load()
            if document.removedKeys.contains(key) { return (true, nil) }
            if let password = document.values[key] { return (true, password) }
            return (false, nil)
        }
    }

    /// Cache a legacy value only if the key is still absent; a concurrent edit or deletion wins.
    func cacheLegacyPasswordIfMissing(_ password: String, forKey key: String) throws -> Bool {
        try withLock {
            var document = try load()
            guard !document.removedKeys.contains(key), document.values[key] == nil else { return false }
            document.values[key] = password
            try save(document)
            return true
        }
    }

    private func withLock<T>(_ operation: () throws -> T) throws -> T {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)

        let descriptor = open(lockURL.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: lockURL.path])
        }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: lockURL.path])
        }
        defer { flock(descriptor, LOCK_UN) }
        return try operation()
    }

    private struct Document: Codable {
        var values: [String: String]
        var removedKeys: Set<String>

        init(values: [String: String] = [:], removedKeys: Set<String> = []) {
            self.values = values
            self.removedKeys = removedKeys
        }
    }

    private func load() throws -> Document {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return Document() }
        let data = try Data(contentsOf: fileURL)
        if let document = try? JSONDecoder().decode(Document.self, from: data) { return document }
        return Document(values: try JSONDecoder().decode([String: String].self, from: data))
    }

    private func save(_ document: Document) throws {
        let data = try JSONEncoder().encode(document)
        try data.writePrivateFile(to: fileURL)
    }
}
