import Foundation

/// 本地元数据目录的布局。Manager 和 Runner 用同一个根目录（默认 Application Support，可用 SAFARIER_HOME 覆盖）。
public struct SafarierWorkspace: Sendable {
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    /// Credentials shared by the manager, CLI and per-profile Runner processes.
    public var credentialStore: WorkspaceCredentialStore {
        WorkspaceCredentialStore(fileURL: root.appendingPathComponent("credentials.json"))
    }

    /// Copies readable legacy Keychain values into the local credential file without presenting UI.
    /// Items blocked by macOS are left untouched and can be replaced by entering a new value.
    @discardableResult
    public func migrateLegacyCredentials() throws -> (migrated: Int, unavailable: Int) {
        var keys = Set<String>()
        for profile in try profiles.all() {
            if let proxy = profile.privateProxy, proxy.username != nil {
                keys.insert(proxy.credentialKey(for: profile.id))
            }
            for account in profile.accounts {
                if let reference = account.passwordReference { keys.insert(ProfilePlatformAccount.credentialKey(for: reference)) }
                if let reference = account.twoFactorReference { keys.insert(ProfilePlatformAccount.credentialKey(for: reference)) }
            }
        }
        for proxy in try proxies.all() where proxy.username != nil {
            keys.insert(proxy.credentialKey)
        }

        let store = credentialStore
        var migrated = 0
        var unavailable = 0
        for key in keys {
            do {
                if try store.migrateLegacyCredential(forKey: key) { migrated += 1 }
            } catch is CredentialStoreError {
                unavailable += 1
            }
        }
        return (migrated, unavailable)
    }

    public static func `default`() throws -> SafarierWorkspace {
        SafarierWorkspace(root: try FileManager.safarierSupportDirectory())
    }

    public var profiles: ProfileRepository { .profiles(in: root) }
    public var proxies: ProxyRepository { .proxies(in: root) }
    public var subscriptions: SubscriptionRepository { .subscriptions(in: root) }
    public var locksDirectory: URL { root.appendingPathComponent("locks", isDirectory: true) }
    public var logsDirectory: URL { root.appendingPathComponent("logs", isDirectory: true) }
    /// sing-box 的配置和 pid 文件（每个 profile 一份）。配置里有节点凭据，Runner 退出时删除。
    public var singboxDirectory: URL { root.appendingPathComponent("sing-box", isDirectory: true) }
    /// 安装包与开关在工作区共享，运行数据仍由各环境的 WebKit 独立保存。
    public var extensionsDirectory: URL { root.appendingPathComponent("extensions", isDirectory: true) }
    public static let extensionPackagesDidChange = Notification.Name("sh.safarier.extensionPackages.changed")
    public var extensionsStoreURL: URL { root.appendingPathComponent("extensions.json") }
    public var pendingCookieImports: PendingCookieImportStore {
        PendingCookieImportStore(directory: root.appendingPathComponent("pending-cookies", isDirectory: true))
    }

    private var extensionRepository: RecordRepository<SafarierExtensionRecord> {
        RecordRepository(store: JSONDocumentStore(fileURL: extensionsStoreURL))
    }

    public func extensionRecords() throws -> [SafarierExtensionRecord] {
        try extensionRepository.all()
    }

    public func extensionResourceURL(for record: SafarierExtensionRecord) -> URL {
        extensionsDirectory.appendingPathComponent(record.packageID.uuidString, isDirectory: true)
    }

    public func extensionManifest(for record: SafarierExtensionRecord) throws -> ExtensionManifest {
        try ExtensionManifest(at: extensionResourceURL(for: record))
    }

    /// 文件夹、.appex 和 ZIP 都只安装资源目录，不记录用户的原始路径。
    @discardableResult
    public func importExtension(from source: URL) throws -> SafarierExtensionRecord {
        try installExtension(prepareExtension(from: source))
    }

    public func prepareExtension(from source: URL, replacing original: SafarierExtensionRecord? = nil) throws -> ExtensionPackage {
        let fm = FileManager.default
        let url = source.standardizedFileURL.resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        guard source.isFileURL, fm.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            throw WorkspaceError.extensionSourceNotFound(url.path)
        }
        let previous = try original.map { try extensionManifest(for: $0) }
        let temp = fm.temporaryDirectory.appendingPathComponent("extension-\(UUID())", isDirectory: true)
        try fm.createDirectory(at: temp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            let resources: URL
            if isDirectory.boolValue {
                let directory = url.pathExtension.lowercased() == "appex" ? url.appendingPathComponent("Contents/Resources") : url
                guard fm.fileExists(atPath: directory.appendingPathComponent("manifest.json").path) else {
                    throw WorkspaceError.invalidExtensionManifest
                }
                resources = temp.appendingPathComponent("resources", isDirectory: true)
                try fm.copyItem(at: directory, to: resources)
            } else {
                guard url.pathExtension.lowercased() == "zip" else { throw WorkspaceError.invalidExtensionArchive }
                resources = try Self.unpackExtension(url, in: temp)
            }
            return try ExtensionPackage(resources: resources, temporaryDirectory: temp, replacing: original, previousManifest: previous)
        } catch {
            try? fm.removeItem(at: temp)
            throw error
        }
    }

    @discardableResult
    public func installExtension(_ package: ExtensionPackage) throws -> SafarierExtensionRecord {
        let manifest = package.manifest
        let fm = FileManager.default
        let installed: SafarierExtensionRecord
        var destination: URL?
        do {
            // 先安装到独立目录。只有元数据原子提交成功后，才能删除被替换的包。
            installed = try extensionRepository.mutateDocument { document in
                let index = try package.replacing.map { try $0.index(in: document.records) }
                let current = index.map { document.records[$0] }
                if document.records.contains(where: {
                    $0.id != current?.id && $0.name == manifest.name && (current == nil || $0.version == manifest.version)
                }) {
                    throw WorkspaceError.extensionAlreadyInstalled(manifest.name)
                }
                let id = current?.id ?? UUID()
                let record = SafarierExtensionRecord(id: id, name: manifest.name, version: manifest.version,
                    manifestVersion: manifest.manifestVersion, packageID: current == nil ? id : UUID(),
                    isEnabled: current?.isEnabled ?? false, needsGlobalConfirmation: current?.needsGlobalConfirmation ?? false)
                try fm.createDirectory(at: extensionsDirectory, withIntermediateDirectories: true)
                let url = extensionResourceURL(for: record)
                destination = url
                try fm.copyItem(at: package.resources, to: url)
                if let index { document.records[index] = record }
                else { document.records.append(record) }
                return record
            }
        } catch {
            if let destination { try? fm.removeItem(at: destination) }
            throw error
        }
        if let original = package.replacing {
            notifyExtensionPackagesChanged()
            do {
                try fm.removeItem(at: extensionResourceURL(for: original))
            } catch CocoaError.fileNoSuchFile {
                // 另一个进程已清理了这个不再被引用的包。
            } catch {
                throw ExtensionPackage.CleanupError(underlying: error)
            }
        }
        return installed
    }

    public func setExtensionEnabled(_ enabled: Bool, for record: SafarierExtensionRecord) throws {
        try extensionRepository.mutateDocument { document in
            let index = try record.index(in: document.records)
            document.records[index].isEnabled = enabled
            document.records[index].needsGlobalConfirmation = false
        }
    }

    public func enabledExtensions() throws -> [SafarierExtensionRecord] {
        try extensionRecords().filter(\.isEnabled)
    }

    public func removeExtension(_ record: SafarierExtensionRecord) throws {
        try extensionRepository.mutateDocument { document in
            let index = try record.index(in: document.records)
            document.records.remove(at: index)
        }
        notifyExtensionPackagesChanged()
    }

    private func notifyExtensionPackagesChanged() {
        DistributedNotificationCenter.default().postNotificationName(
            Self.extensionPackagesDidChange, object: ProfilesSyncNotification.workspaceScope(for: root),
            userInfo: nil, deliverImmediately: true
        )
    }

    @discardableResult
    public func removeExtension(name: String) throws -> SafarierExtensionRecord {
        let matches = try extensionRecords().filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        guard let record = matches.first else { throw WorkspaceError.extensionNameNotFound(name) }
        guard matches.count == 1 else { throw WorkspaceError.ambiguousExtensionName(name) }
        try removeExtension(record)
        return record
    }

    /// 和安装共用文件锁，避免回收已经复制、尚未写入 extensions.json 的新包。
    public func cleanUpUnusedExtensionPackages() throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: extensionsStoreURL.path), fm.fileExists(atPath: extensionsDirectory.path) else { return }
        try extensionRepository.withLockedDocument { document in
            let installed = Set(document.records.map(\.packageID))
            for url in try fm.contentsOfDirectory(at: extensionsDirectory, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]) {
                guard let id = UUID(uuidString: url.lastPathComponent), !installed.contains(id) else { continue }
                let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                if values.isDirectory == true, values.isSymbolicLink != true,
                   fm.fileExists(atPath: url.appendingPathComponent("manifest.json").path) {
                    try fm.removeItem(at: url)
                }
            }
        }
    }

    private static func unpackExtension(_ source: URL, in temp: URL) throws -> URL {
        let fm = FileManager.default
        let archive = temp.appendingPathComponent("source.zip")
        let output = temp.appendingPathComponent("resources", isDirectory: true)
        let maxBytes = 256 * 1024 * 1024
        // 校验和解包使用同一份快照，避免原文件被替换。bsdtar 也识别其他格式，只接收 ZIP。
        let values = try source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let size = values.fileSize, size <= maxBytes else { throw WorkspaceError.invalidExtensionArchive }
        try fm.copyItem(at: source, to: archive)
        let file = try FileHandle(forReadingFrom: archive)
        defer { try? file.close() }
        guard try file.read(upToCount: 4) == Data([0x50, 0x4b, 3, 4]) else { throw WorkspaceError.invalidExtensionArchive }

        func tar(_ arguments: [String]) throws -> String {
            let process = Process(), pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
            process.arguments = arguments + ["-f", archive.path, "--options", "zip:!mac-ext", "--exclude", "__MACOSX", "--exclude", "._*"]
            process.environment = ["LC_ALL": "en_US.UTF-8", "COPYFILE_DISABLE": "1"]
            process.standardInput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.standardOutput = pipe
            try process.run()
            defer { try? pipe.fileHandleForReading.close(); process.waitUntilExit() }
            var data = Data()
            while let chunk = try pipe.fileHandleForReading.read(upToCount: 65536), !chunk.isEmpty {
                guard data.count + chunk.count <= 8 * 1024 * 1024 else {
                    process.terminate()
                    throw WorkspaceError.invalidExtensionArchive
                }
                data.append(chunk)
            }
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw WorkspaceError.invalidExtensionArchive }
            return String(decoding: data, as: UTF8.self)
        }

        // 先检查整个归档，只解出普通文件和目录，不让链接、越界路径或超大资源进入工作区。
        let listing = try tar(["-tv", "--numeric-owner"])
        var remaining = maxBytes
        var root: URL?
        for (index, line) in listing.split(separator: "\n", maxSplits: 10000).enumerated() {
            let fields = line.split(separator: " ", maxSplits: 8)
            guard index < 10000, fields.count == 9, line.first == "-" || line.first == "d",
                  let bytes = Int(fields[4]), (0...remaining).contains(bytes),
                  !fields[8].hasPrefix("/"), !fields[8].contains("\\"), !fields[8].split(separator: "/").contains("..") else {
                throw WorkspaceError.invalidExtensionArchive
            }
            remaining -= bytes
            if line.first == "-", fields[8].split(separator: "/").last == "manifest.json" {
                guard root == nil else { throw WorkspaceError.multipleExtensionManifests }
                root = output.appendingPathComponent(String(fields[8])).deletingLastPathComponent().standardizedFileURL
            }
        }
        guard let root else { throw WorkspaceError.invalidExtensionManifest }
        try fm.createDirectory(at: output, withIntermediateDirectories: false)
        _ = try tar(["-xk", "--no-mac-metadata", "--no-xattrs", "--no-fflags", "--no-same-owner", "--no-same-permissions", "-C", output.path])
        return root
    }

    public func isRunning(_ profileID: UUID) -> Bool {
        ProfileLock.isHeld(profileID: profileID, in: locksDirectory)
    }

    /// 正在运行的 Runner 的 pid（从锁文件读）。
    public func runnerPID(_ profileID: UUID) -> Int32? {
        ProfileLock.holderPID(profileID: profileID, in: locksDirectory)
    }

    /// 图形管理器是否正在运行（按 `locks/manager.lock` 判断）。
    public func isManagerRunning() -> Bool {
        ManagerLock.isHeld(in: locksDirectory)
    }

    /// 正在运行的图形管理器 pid（从 `locks/manager.lock` 读）。
    public func managerPID() -> Int32? {
        ManagerLock.holderPID(in: locksDirectory)
    }

    /// 当前工作目录对应的跨进程唤醒通知隔离键。
    public var managerWakeupScope: String {
        ManagerWakeup.workspaceScope(for: root)
    }

    /// Runner 的 stdout/stderr 追加到这里，和 `RunnerLauncher` 的命名一致。
    public func runnerLogURL(for profileID: UUID) -> URL {
        logsDirectory.appendingPathComponent("\(profileID.uuidString).log")
    }

    /// 持久环境的浏览历史和上次会话的标签（每个环境一个文件，见 `BrowsingHistoryStore`）。
    public var historyDirectory: URL { root.appendingPathComponent("history", isDirectory: true) }

    public func historyURL(for profileID: UUID) -> URL {
        historyDirectory.appendingPathComponent("\(profileID.uuidString).json")
    }

    /// 删除环境之后清掉它留下的文件：Runner 日志、锁文件、sing-box 的配置（含节点凭据）和 pid、浏览历史。
    /// 只在环境没在运行时调用。
    public func removeRunnerArtifacts(for profileID: UUID) {
        let id = profileID.uuidString
        for url in [
            runnerLogURL(for: profileID),
            historyURL(for: profileID),
            locksDirectory.appendingPathComponent("\(id).lock"),
            singboxDirectory.appendingPathComponent("\(id).json"),
            singboxDirectory.appendingPathComponent("\(id).pid"),
            singboxDirectory.appendingPathComponent("mieru/\(id).json"),
            singboxDirectory.appendingPathComponent("mieru/\(id).pid"),
            pendingCookieImports.url(for: profileID),
        ] {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// 显式网址覆盖本次启动列表；否则按顺序打开启用项，探针只取第一项。
    public func runnerSpec(
        for profile: Profile,
        url: URL? = nil,
        probe: Bool = false,
        spiOverride: SPIFeatures? = nil,
        background: Bool = false
    ) -> RunnerLaunchSpec {
        let urls = url.map { [$0] } ?? profile.startupURLs
        return RunnerLaunchSpec(
            profileID: profile.id,
            languages: profile.resolvedLanguages(),
            timeZoneIdentifier: profile.followProxyTimeZone ? nil : profile.timeZoneIdentifier,
            probe: probe,
            spiOverride: spiOverride,
            background: background,
            showProfileInfo: !probe && url == nil,
            startURLs: probe ? Array(urls.prefix(1)) : urls
        )
    }

    /// 起一个独立的 Runner 窗口进程，返回 pid。命令行 `launch` 和图形管理器共用。
    /// `launcher` 为 nil 时用当前可执行文件，日志写到 `logsDirectory`。
    @discardableResult
    public func launch(
        _ profile: Profile,
        url: URL? = nil,
        spiOverride: SPIFeatures? = nil,
        background: Bool = false,
        launcher: RunnerLauncher? = nil
    ) throws -> Int32 {
        guard !isRunning(profile.id) else { throw WorkspaceError.alreadyRunning(profile.id) }
        let launcher = launcher ?? RunnerLauncher(logDirectory: logsDirectory)
        return try launcher.launch(runnerSpec(for: profile, url: url, spiOverride: spiOverride, background: background))
    }
}

public extension SafarierWorkspace {
    /// profile 绑定的订阅节点；没绑定时返回 nil，绑定了但找不到时抛错。
    func boundNode(for profile: Profile) throws -> (subscription: Subscription, node: SubscriptionNode)? {
        guard let subscriptionID = profile.subscriptionID else { return nil }
        guard let subscription = try subscriptions.record(id: subscriptionID) else {
            throw WorkspaceError.subscriptionNotFound(subscriptionID)
        }
        let name = profile.nodeName ?? ""
        guard let node = subscription.nodes.first(where: { $0.name == name }) else {
            throw WorkspaceError.nodeNotFound(subscription: subscription.name, node: name)
        }
        return (subscription, node)
    }
}

public enum WorkspaceError: Error, Equatable {
    case alreadyRunning(UUID)
    case subscriptionNotFound(UUID)
    case nodeNotFound(subscription: String, node: String)
    case extensionSourceNotFound(String)
    case invalidExtensionArchive
    case multipleExtensionManifests
    case invalidExtensionManifest
    case unsupportedExtensionManifestVersion(Double)
    case extensionAlreadyInstalled(String)
    case extensionNotFound(UUID)
    case extensionNameNotFound(String)
    case ambiguousExtensionName(String)
    case extensionMismatch
    case extensionVersionNotNewer
    case extensionChanged
}

public struct SafarierExtensionRecord: ValidatableRecord, Equatable {
    /// id 是 WebKit 数据身份；packageID 只定位这个版本的只读资源。
    public let id: UUID
    public let packageID: UUID
    public let name: String
    public let version: String
    public let manifestVersion: Double
    public fileprivate(set) var isEnabled: Bool
    public fileprivate(set) var needsGlobalConfirmation: Bool

    public init(id: UUID = UUID(), name: String, version: String, manifestVersion: Double,
                packageID: UUID? = nil, isEnabled: Bool = false, needsGlobalConfirmation: Bool = false) {
        self.id = id
        self.packageID = packageID ?? id
        self.name = name
        self.version = version
        self.manifestVersion = manifestVersion
        self.isEnabled = isEnabled
        self.needsGlobalConfirmation = needsGlobalConfirmation
    }

    private enum LegacyKey: CodingKey { case enabledProfileIDs }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        packageID = try values.decodeIfPresent(UUID.self, forKey: .packageID) ?? id
        name = try values.decode(String.self, forKey: .name)
        version = try values.decode(String.self, forKey: .version)
        manifestVersion = try values.decode(Double.self, forKey: .manifestVersion)
        if let enabled = try values.decodeIfPresent(Bool.self, forKey: .isEnabled) {
            isEnabled = enabled
            needsGlobalConfirmation = try values.decodeIfPresent(Bool.self, forKey: .needsGlobalConfirmation) ?? false
        } else {
            // 旧版对个别环境的授权不能自动扩展到所有环境（包括将来新建的环境）。
            let legacy = try decoder.container(keyedBy: LegacyKey.self)
            needsGlobalConfirmation = try !legacy.decode(Set<UUID>.self, forKey: .enabledProfileIDs).isEmpty
            isEnabled = false
        }
        try validate()
    }

    fileprivate func index(in records: [Self]) throws -> Int {
        guard let index = records.firstIndex(where: { $0.id == id }) else { throw WorkspaceError.extensionNotFound(id) }
        guard records[index].packageID == packageID else { throw WorkspaceError.extensionChanged }
        return index
    }

    public func validate() throws {
        try Self.validate(name: name, version: version, manifestVersion: manifestVersion)
    }

    static func validate(name: String, version: String, manifestVersion: Double) throws {
        guard !name.isEmpty, !version.isEmpty else { throw WorkspaceError.invalidExtensionManifest }
        guard manifestVersion == 2 || manifestVersion == 3 else {
            throw WorkspaceError.unsupportedExtensionManifestVersion(manifestVersion)
        }
    }
}
