import Foundation

/// 管理器展示的是安装包声明的权限，是否授予仍由 WebKit 运行时决定。
public struct ExtensionManifest: Sendable, Equatable {
    public let name: String
    public let version: String
    public let manifestVersion: Double
    public let summary: String
    public let iconURL: URL?
    public let permissions: [String]
    public let sites: [String]
    private let key: String?

    init(at directory: URL) throws {
        let root = directory.standardizedFileURL.resolvingSymlinksInPath()
        // 图标和本地化文件名都来自清单，只读取包内资源。
        func resource(_ path: String) -> URL? {
            let url = root.appendingPathComponent(path).standardizedFileURL.resolvingSymlinksInPath()
            guard url.path.hasPrefix(root.path + "/") else { return nil }
            return url
        }
        guard let url = resource("manifest.json"), FileManager.default.fileExists(atPath: url.path) else {
            throw WorkspaceError.invalidExtensionManifest
        }
        let data = try Data(contentsOf: url)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let name = json["name"] as? String, let version = json["version"] as? String,
              let manifestVersion = json["manifest_version"] as? NSNumber else {
            throw WorkspaceError.invalidExtensionManifest
        }
        let messages: [String: [String: Any]]
        if let locale = json["default_locale"] as? String,
           let url = resource("_locales/\(locale)/messages.json"), let data = try? Data(contentsOf: url),
           let translations = try? JSONSerialization.jsonObject(with: data) as? [String: [String: Any]] {
            messages = translations
        } else {
            messages = [:]
        }
        func localized(_ value: String) -> String {
            guard value.hasPrefix("__MSG_"), value.hasSuffix("__") else { return value }
            let id = String(value.dropFirst(6).dropLast(2))
            return messages[id]?["message"] as? String ?? value
        }
        let rawName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.name = localized(rawName).trimmingCharacters(in: .whitespacesAndNewlines)
        self.version = version.trimmingCharacters(in: .whitespacesAndNewlines)
        self.manifestVersion = manifestVersion.doubleValue
        self.key = json["key"] as? String
        self.summary = localized(json["description"] as? String ?? "")
        let action = (json["action"] ?? json["browser_action"]) as? [String: Any]
        let icons = json["icons"] as? [String: String] ?? action?["default_icon"] as? [String: String] ?? [:]
        let sizes = icons.keys.compactMap(Int.init).sorted()
        let size = sizes.first { $0 >= 64 } ?? sizes.last
        self.iconURL = (size.flatMap { icons[String($0)] } ?? action?["default_icon"] as? String).flatMap(resource)

        // MV2 把站点和 API 放在同一个 permissions 里；内容脚本还会单独声明匹配站点。
        let requested = Set(json["permissions"] as? [String] ?? [])
        let hosts = requested.filter { $0 == "<all_urls>" || $0.contains("://") }
        let scripts = json["content_scripts"] as? [[String: Any]] ?? []
        self.permissions = requested.subtracting(hosts).sorted()
        self.sites = hosts.union(json["host_permissions"] as? [String] ?? [])
            .union(scripts.flatMap { $0["matches"] as? [String] ?? [] }).sorted()
    }

    func checkUpdate(from installed: ExtensionManifest) throws {
        // 不同扩展可能都把原始名称写成 __MSG_name__，不能用相同的占位符认定是同一个扩展。
        guard name == installed.name, installed.key == nil || installed.key == key else {
            throw WorkspaceError.extensionMismatch
        }
        guard version.compare(installed.version, options: .numeric) == .orderedDescending else {
            throw WorkspaceError.extensionVersionNotNewer
        }
    }
}

/// 从预览到确认使用同一份本地快照，取消时随草稿一起释放。
public final class ExtensionPackage: Sendable {
    /// 新版已经提交，清理错误不能作为安装失败回滚。
    public struct CleanupError: Error {
        public let underlying: Error
    }

    public let manifest: ExtensionManifest
    public let replacing: SafarierExtensionRecord?
    public let previousManifest: ExtensionManifest?
    let resources: URL
    private let temporaryDirectory: URL

    init(resources: URL, temporaryDirectory: URL, replacing: SafarierExtensionRecord?, previousManifest: ExtensionManifest?) throws {
        let manifest = try ExtensionManifest(at: resources)
        try SafarierExtensionRecord.validate(name: manifest.name, version: manifest.version, manifestVersion: manifest.manifestVersion)
        if let previousManifest { try manifest.checkUpdate(from: previousManifest) }
        self.manifest = manifest
        self.replacing = replacing
        self.previousManifest = previousManifest
        self.resources = resources
        self.temporaryDirectory = temporaryDirectory
    }

    deinit { try? FileManager.default.removeItem(at: temporaryDirectory) }
}
