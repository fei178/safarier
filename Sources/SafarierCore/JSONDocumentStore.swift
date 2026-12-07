import Foundation
import Darwin

/// 通用的本地 JSON 元数据存储：带版本号，原子写入，文件不存在时视为空列表。
/// 含自定义出站等敏感字段的记录使用私有文件写入。
public final class JSONDocumentStore<Record: Codable & Sendable>: @unchecked Sendable {
    public struct Document: Codable {
        public var version: Int
        public var records: [Record]
        var profileNumbers: ProfileNumbers?
        var organization: ProfileOrganization?
        var lastIPs: [String: String]?
    }

    // 旧版不认识链式代理与环境专属代理；其它记录仍使用版本 1。
    public static var currentVersion: Int {
        if Record.self == Profile.self { return 5 }
        return Record.self == ProxySettings.self ? 2 : 1
    }

    public let fileURL: URL
    private let privateFile: Bool

    public init(fileURL: URL, privateFile: Bool = false) {
        self.fileURL = fileURL
        self.privateFile = privateFile
    }

    public func load() throws -> [Record] {
        try loadDocument().records
    }

    func loadDocument() throws -> Document {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return Document(version: 1, records: []) }
        return try Self.decodeDocument(Data(contentsOf: fileURL))
    }

    public func save(_ records: [Record]) throws {
        try save(records, profileNumbers: nil)
    }

    func save(_ records: [Record], profileNumbers: ProfileNumbers?, organization: ProfileOrganization? = nil, lastIPs: [String: String]? = nil) throws {
        let data = try Self.encode(records, profileNumbers: profileNumbers, organization: organization, lastIPs: lastIPs)
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if privateFile {
            try data.writePrivateFile(to: fileURL)
        } else {
            try data.write(to: fileURL, options: .atomic)
        }
    }

    public static func encode(_ records: [Record]) throws -> Data {
        try encode(records, profileNumbers: nil)
    }

    private static func encode(_ records: [Record], profileNumbers: ProfileNumbers?, organization: ProfileOrganization? = nil, lastIPs: [String: String]? = nil) throws -> Data {
        let encoder = JSONEncoder()
        // 用默认的参考日秒数（Double）：能精确往返。ISO 8601 会丢掉秒以下精度，读回的记录就不再相等。
        encoder.dateEncodingStrategy = .deferredToDate
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        // 旧版忽略未知字段，含新代理配置时用文档版本阻止它误判出站方式。
        let hasUpstream = (records as? [ProxySettings])?.contains { $0.upstream != nil } == true
        let hasPrivateProxy = (records as? [Profile])?.contains { $0.privateProxy != nil } == true
        if let profiles = records as? [Profile], profiles.contains(where: { !$0.accounts.isEmpty }) {
            let numbers = try profileNumbers ?? ProfileNumbers(existing: profiles)
            return try encoder.encode(Document(version: 5, records: records, profileNumbers: numbers,
                                               organization: organization ?? .init(), lastIPs: lastIPs))
        }
        let version = organization != nil ? 4 : profileNumbers != nil ? 3 : (hasUpstream || hasPrivateProxy ? 2 : 1)
        return try encoder.encode(Document(version: version, records: records, profileNumbers: profileNumbers, organization: organization, lastIPs: lastIPs))
    }

    public static func decode(_ data: Data) throws -> [Record] {
        try decodeDocument(data).records
    }

    private static func decodeDocument(_ data: Data) throws -> Document {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .deferredToDate
        let document = try decoder.decode(Document.self, from: data)
        guard document.version <= currentVersion else {
            throw StoreError.unsupportedVersion(document.version)
        }
        if document.version >= 3, let profiles = document.records as? [Profile] {
            guard let numbers = document.profileNumbers, numbers.matches(profiles) else {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
        if document.version >= 4, let profiles = document.records as? [Profile] {
            guard let organization = document.organization else { throw CocoaError(.fileReadCorruptFile) }
            try organization.validate(profiles: profiles)
        }
        return document
    }

    public enum StoreError: Error, Equatable {
        case unsupportedVersion(Int)
    }
}

extension Data {
    func writePrivateFile(to fileURL: URL) throws {
        // 先以 0600 创建临时文件再原子替换，避免首次保存时短暂暴露认证信息。
        let temporary = fileURL.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard FileManager.default.createFile(atPath: temporary.path, contents: self, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        guard rename(temporary.path, fileURL.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: fileURL.path])
        }
    }
}

public extension FileManager {
    /// `~/Library/Application Support/Safarier/`；设置了 `SAFARIER_HOME` 时改用该目录（测试、冒烟用）。
    static func safarierSupportDirectory() throws -> URL {
        if let override = ProcessInfo.processInfo.environment["SAFARIER_HOME"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        return base.appendingPathComponent("Safarier", isDirectory: true)
    }
}
