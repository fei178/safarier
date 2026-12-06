import Foundation

/// 新环境首次启动前待写入的 Cookie。文件由 PendingCookieImportStore 以 0600 保存。
public struct PendingCookieImport: Codable, Equatable, Sendable {
    public let raw: String
    public let targetDomain: String

    public init(raw: String, targetDomain: String = "") {
        self.raw = raw
        self.targetDomain = targetDomain
    }
}

public struct PendingCookieImportStore: Sendable {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public func stage(_ pending: PendingCookieImport, for profileID: UUID) throws {
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try JSONEncoder().encode(pending).writePrivateFile(to: url(for: profileID))
    }

    public func load(for profileID: UUID) throws -> PendingCookieImport? {
        let url = url(for: profileID)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try JSONDecoder().decode(PendingCookieImport.self, from: Data(contentsOf: url))
    }

    public func remove(for profileID: UUID) throws {
        do {
            try FileManager.default.removeItem(at: url(for: profileID))
        } catch CocoaError.fileNoSuchFile { }
    }

    func url(for profileID: UUID) -> URL {
        directory.appendingPathComponent("\(profileID.uuidString).json")
    }
}
