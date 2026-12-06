import Darwin
import Foundation

/// Stores machine-license values in a private local file without prompting for Keychain access.
final class FileCredentialStore: CredentialStore, InsertIfMissingCredentialStore, @unchecked Sendable {
    private let fileURL: URL
    private let lockURL: URL

    init(fileURL: URL) {
        self.fileURL = fileURL
        self.lockURL = fileURL.deletingLastPathComponent().appendingPathComponent("credentials.lock")
    }

    func password(forKey key: String) throws -> String? {
        try withLock { try load()[key] }
    }

    func setPassword(_ password: String, forKey key: String) throws {
        try withLock {
            var values = try load()
            values[key] = password
            try save(values)
        }
    }

    func removePassword(forKey key: String) throws {
        try withLock {
            var values = try load()
            values[key] = nil
            try save(values)
        }
    }

    func insertPasswordIfMissing(_ password: String, forKey key: String) throws {
        try withLock {
            var values = try load()
            guard values[key] == nil else { return }
            values[key] = password
            try save(values)
        }
    }

    private func withLock<T>(_ operation: () throws -> T) throws -> T {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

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

    private func load() throws -> [String: String] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [:] }
        return try JSONDecoder().decode([String: String].self, from: Data(contentsOf: fileURL))
    }

    private func save(_ values: [String: String]) throws {
        let data = try JSONEncoder().encode(values)
        try data.writePrivateFile(to: fileURL)
    }
}
