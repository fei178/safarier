import Foundation
import SafarierCore
import SafarierNetwork
import SafarierWebKit

/// 命令行 Manager。图形管理器（ManagerGUI）和这里共用 SafarierCore 的仓库和 `SafarierWorkspace.launch`。
@MainActor
enum ManagerCLI {
    static let usage = L10n.text("""
    用法：
      safarier profile list
      safarier profile create --name NAME [--mode persistent|ephemeral] [--lang proxy|timezone|en-US,en] [--tz proxy|system|America/Los_Angeles] [--url https://example.com] [--proxy PROXY_ID | --sub SUBSCRIPTION_ID --node NODE_NAME] [--device MODEL] [--notes TEXT] [--spi default|none|all|afp,tz,webrtc,safari,webgpu,fontlist]
      safarier profile update PROFILE_ID [--name NAME] [--lang proxy|timezone|en-US,en] [--tz proxy|system|ZONE] [--url URL|none] [--proxy PROXY_ID|none | --sub SUBSCRIPTION_ID --node NODE_NAME | --node none] [--device MODEL|none] [--notes TEXT] [--spi default|none|all|afp,tz,webrtc,safari,webgpu,fontlist]
      safarier profile clone PROFILE_ID [--name NAME]
      safarier profile delete PROFILE_ID [--purge-data]
      safarier proxy list
      safarier proxy add --name NAME --kind socks5|httpConnect --host HOST --port PORT [--username USER] [--password-stdin] [--upstream-proxy ID | --upstream-sub ID --upstream-node NAME | --upstream-json-file PATH]
      safarier proxy update PROXY_ID [--upstream-proxy ID|none | --upstream-sub ID --upstream-node NAME | --upstream-json-file PATH]
      safarier proxy delete PROXY_ID
      safarier sub add --name NAME --url URL|节点链接|-
      safarier sub list
      safarier sub update [SUBSCRIPTION_ID]
      safarier sub nodes SUBSCRIPTION_ID
      safarier device list
      safarier device check [MODEL]
      safarier ext list
      safarier ext add PATH
      safarier ext remove NAME
      safarier launch PROFILE_ID [--url URL] [--spi LIST] [--background]
      safarier probe PROFILE_ID [--url URL] [--spi LIST]
    --sub/--node：出站走订阅里的节点（按节点名匹配，名字带空格时加引号）；启动时自动起 sing-box 转成本地 SOCKS5。
           和 --proxy 二选一：设了一个就清掉另一个。
    --lang/--tz：proxy（或 auto）= 跟随代理，每次启动按代理出口 IP 的国家自动设置；
           --lang timezone（兼容 system / none）= 按生效时区匹配；--tz system（或 none）= 跟随系统时区。
           其它值是语言标签（逗号分隔）或时区标识。未自定义语言时优先匹配生效时区，无地区时区时跟随系统。
    --device：机型规格（见 device list），用于估算初始视口并设置目标像素比和显示能力。
    device check：只测内置空白页；省略机型时测宿主。原生回读不代表网页验证通过。
    --spi：系统 WebKit 原生隐私能力。afp=高级隐私保护（反指纹），tz=引擎层时区同步，webrtc=关闭 WebRTC，
           safari=打开起源浏览器接口（ApplePaySession、PushManager、navigator.mediaDevices），并关闭用户安装字体，
           webgpu=打开 WebGPU（macOS 15 上默认关闭），
           fontlist=按环境语言过滤内置与下载的中日韩专用字体（如英文环境隐藏宋体、冬青黑体、苹方），保留通用字体回退。
           新建环境默认 default（afp,tz,safari,fontlist）；all 是全部六项。launch/probe 上的 --spi 只覆盖这一次运行。
    sub add --url：订阅网址（http / https / file），或直接给节点链接（ss:// ss2022:// vless:// vmess:// trojan:// anytls:// socks://，
           多条用换行分隔，也可以是 Base64；- 表示从标准输入读）。直接给的链接保存在元数据目录的 subscriptions-inline/ 里，
           sub update 时重新读它。订阅里 hysteria2 等暂不支持的协议会跳过，其余节点照常导入。
    profile clone：复制全部设置到新环境（新 ID，不复制 Cookie 等网站数据），默认名字加「副本」。
    前置连接：本机 → 前置代理/节点 → 当前代理 → 网站。仅支持两跳；--upstream-proxy none 清除前置。
           自定义前置从文件读取单个 sing-box 出站 JSON，避免认证信息出现在命令行参数中。
    环境变量 SAFARIER_HOME 可覆盖元数据目录（默认 ~/Library/Application Support/Safarier）。
    """) + "\n" + L10n.text("profile create/update 的 --url 可重复，按顺序替换启动页签列表；--url none 清空列表，省略时保留原配置。launch --url 只覆盖本次启动。") + "\n" + L10n.text("profile create/update 的 --bypass-system-proxy 可在直连模式下强制使用本机网络（绕过系统代理与 TUN），与 --proxy/--sub/--node 互斥；--no-bypass-system-proxy 关闭该选项。")

    static func run(_ arguments: [String]) -> Int32 {
        do {
            // 本地检查不打开工作区，也不读取或迁移任何环境的凭据。
            if arguments.starts(with: ["device", "check"]) {
                let model = try checkModel(arguments.dropFirst(2))
                try RunnerMain.checkDevice(model)
            }
            let workspace = try SafarierWorkspace.default()
            _ = try workspace.migrateLegacyCredentials()
            switch (arguments.first, arguments.dropFirst().first) {
            case ("profile", "list"): return try listProfiles(workspace)
            case ("profile", "create"): return try createProfile(workspace, try ParsedArguments(arguments.dropFirst(2), flags: ["--bypass-system-proxy"]))
            case ("profile", "update"): return try updateProfile(workspace, try ParsedArguments(arguments.dropFirst(2), flags: ["--bypass-system-proxy", "--no-bypass-system-proxy"]))
            case ("profile", "clone"): return try cloneProfile(workspace, try ParsedArguments(arguments.dropFirst(2)))
            case ("profile", "delete"): return try deleteProfile(workspace, try ParsedArguments(arguments.dropFirst(2), flags: ["--purge-data"]))
            case ("proxy", "list"): return try listProxies(workspace)
            case ("proxy", "add"): return try addProxy(workspace, try ParsedArguments(arguments.dropFirst(2), flags: ["--password-stdin"]))
            case ("proxy", "update"): return try updateProxy(workspace, try ParsedArguments(arguments.dropFirst(2)))
            case ("proxy", "delete"): return try deleteProxy(workspace, try ParsedArguments(arguments.dropFirst(2)))
            case ("sub", "add"): return try addSubscription(workspace, try ParsedArguments(arguments.dropFirst(2)))
            case ("sub", "list"): return try listSubscriptions(workspace)
            case ("sub", "update"): return try updateSubscriptions(workspace, try ParsedArguments(arguments.dropFirst(2)))
            case ("sub", "nodes"): return try listNodes(workspace, try ParsedArguments(arguments.dropFirst(2)))
            case ("device", "list"): return listDevices()
            case ("ext", "list"): return try listExtensions(workspace)
            case ("ext", "add"): return try addExtension(workspace, try ParsedArguments(arguments.dropFirst(2)))
            case ("ext", "remove"): return try removeExtension(workspace, try ParsedArguments(arguments.dropFirst(2)))
            case ("launch", _): return try launch(workspace, try ParsedArguments(arguments.dropFirst(), flags: ["--background"]), probe: false)
            case ("probe", _): return try launch(workspace, try ParsedArguments(arguments.dropFirst()), probe: true)
            case ("help", _), ("--help", _), ("-h", _), (nil, _):
                print(usage)
                return 0
            default:
                printError(L10n.text("未知命令：%@\n%@", arguments.joined(separator: " "), usage))
                return 64
            }
        } catch let error as CLIError {
            printError(error.message)
            return 64
        } catch {
            printError(L10n.text("失败：%@", String(describing: error)))
            return 1
        }
    }

    // MARK: - proxy

    private static func listProxies(_ workspace: SafarierWorkspace) throws -> Int32 {
        let proxies = try workspace.proxies.all()
        let names = Dictionary(uniqueKeysWithValues: proxies.map { ($0.id, $0.name) })
        let rows = proxies.map { proxy in
            [proxy.id.uuidString, proxy.kind.rawValue, "\(proxy.host):\(proxy.port)", proxy.username ?? "-", proxy.name,
             upstreamLabel(proxy.upstream, names: names)]
        }
        printTable(["ID", "KIND", "ENDPOINT", "USER", "NAME", "UPSTREAM"], rows)
        return 0
    }

    private static func upstreamLabel(_ upstream: ProxyUpstream?, names: [UUID: String]) -> String {
        switch upstream {
        case .proxy(let id): return names[id] ?? "missing-proxy"
        case .node(_, let name): return "node:\(name)"
        case .custom: return "custom:sing-box"
        case nil: return "-"
        }
    }

    private static func parseProxyUpstream(_ args: ParsedArguments) throws -> ProxyUpstream? {
        let proxy = args.value("--upstream-proxy")
        let subscription = args.value("--upstream-sub")
        let node = args.value("--upstream-node")
        let file = args.value("--upstream-json-file")
        let choices = (proxy == nil ? 0 : 1) + (subscription == nil && node == nil ? 0 : 1) + (file == nil ? 0 : 1)
        guard choices <= 1 else { throw CLIError(L10n.text("前置代理、前置订阅节点和自定义前置只能选择一种")) }
        if let proxy {
            if proxy == "none" { return nil }
            guard let id = UUID(uuidString: proxy) else { throw CLIError(L10n.text("--upstream-proxy 需要合法 UUID 或 none")) }
            return .proxy(id)
        }
        if subscription != nil || node != nil {
            guard let subscription, let id = UUID(uuidString: subscription), let node, !node.isEmpty else {
                throw CLIError(L10n.text("--upstream-sub 需要合法 UUID，并同时提供 --upstream-node"))
            }
            return .node(subscriptionID: id, name: node)
        }
        if let file {
            let json = try String(contentsOfFile: file, encoding: .utf8)
            return .custom(try CustomOutbound.checked(json))
        }
        return nil
    }

    private static func updateProxy(_ workspace: SafarierWorkspace, _ args: ParsedArguments) throws -> Int32 {
        let id = try args.positionalUUID(0, name: "PROXY_ID")
        guard var proxy = try workspace.proxies.record(id: id) else { throw CLIError(L10n.text("找不到代理")) }
        guard ["--upstream-proxy", "--upstream-sub", "--upstream-node", "--upstream-json-file"].contains(where: { args.value($0) != nil }) else {
            throw CLIError(L10n.text("请提供前置连接选项；--upstream-proxy none 清除前置"))
        }
        proxy.upstream = try parseProxyUpstream(args)
        try workspace.updateProxy(proxy)
        print(L10n.text("已更新 %@；关联环境重启后生效", proxy.name))
        return 0
    }

    private static func addProxy(_ workspace: SafarierWorkspace, _ args: ParsedArguments) throws -> Int32 {
        guard let kind = ProxyKind(rawValue: try args.required("--kind")) else {
            throw CLIError(L10n.text("--kind 只能是 socks5 或 httpConnect"))
        }
        guard let port = Int(try args.required("--port")) else { throw CLIError(L10n.text("--port 必须是整数")) }
        let username = args.value("--username")
        let wantsPassword = args.flag("--password-stdin")
        if wantsPassword, username == nil {
            throw CLIError(L10n.text("--password-stdin 需要同时给 --username"))
        }
        if username != nil, !wantsPassword {
            throw CLIError(L10n.text("给了 --username 就要用 --password-stdin 提供密码"))
        }

        let proxy = ProxySettings(
            name: try args.required("--name"),
            kind: kind,
            host: try args.required("--host"),
            port: port,
            username: username,
            upstream: try parseProxyUpstream(args)
        )
        try workspace.validateProxyChain(proxy)
        if wantsPassword {
            guard let password = readLine(strippingNewline: true), !password.isEmpty else {
                throw CLIError(L10n.text("没有从标准输入读到密码"))
            }
            try workspace.credentialStore.setPassword(password, forKey: proxy.credentialKey)
        }
        do {
            try workspace.insertProxy(proxy)
        } catch {
            try? workspace.credentialStore.removePassword(forKey: proxy.credentialKey)
            throw error
        }
        print(proxy.id.uuidString)
        return 0
    }

    private static func deleteProxy(_ workspace: SafarierWorkspace, _ args: ParsedArguments) throws -> Int32 {
        let id = try args.positionalUUID(0, name: "PROXY_ID")
        let users = try workspace.profiles.all().filter { $0.proxyID == id }
        guard users.isEmpty else {
            throw CLIError(L10n.text("还有 profile 在用这个代理：%@", users.map(\.name).joined(separator: ", ")))
        }
        let removed = try workspace.proxies.delete(id: id) { records in
            let exits = records.filter { $0.upstream?.proxyID == id }
            guard exits.isEmpty else { throw CLIError("这些代理仍将它用作前置：\(exits.map(\.name).joined(separator: "、"))") }
        }
        try workspace.credentialStore.removePassword(forKey: removed.credentialKey)
        print(L10n.text("已删除代理 %@", removed.name))
        return 0
    }

    // MARK: - subscriptions

    private static func listSubscriptions(_ workspace: SafarierWorkspace) throws -> Int32 {
        let rows = try workspace.subscriptions.all().map { subscription in
            [
                subscription.id.uuidString,
                subscription.name,
                subscription.url.absoluteString,
                "\(subscription.nodes.count)",
                subscription.updatedAt.map(Self.displayDate) ?? "-",
            ]
        }
        printTable(["ID", "NAME", "URL", "NODES", "UPDATED"], rows)
        return 0
    }

    /// 订阅网址先拉取成功再保存；直接给的节点链接先解析成功，原文存成本机文件，订阅地址指向它（和图形界面一致）。
    private static func addSubscription(_ workspace: SafarierWorkspace, _ args: ParsedArguments) throws -> Int32 {
        let name = try args.required("--name")
        var input = try args.required("--url")
        if input == "-" {
            input = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
        }
        let id = UUID()
        let url: URL
        var result = SubscriptionParseResult(nodes: [])
        do {
            if let remote = InlineSubscription.subscriptionURL(from: input) {
                url = remote
                try waitForMainActorTask {
                    result = try await SubscriptionFetcher().fetchResult(from: remote)
                }
            } else {
                let stored = try InlineSubscription.store(input, id: id, in: workspace.root)
                url = stored.url
                result = stored.result
            }
        } catch {
            // 解析错误里可能带着整行链接（含密码）：只显示概要。
            throw CLIError(L10n.text("添加订阅失败：%@", DisplayText.describe(error)))
        }
        let subscription = Subscription(id: id, name: name, url: url, updatedAt: Date(), nodes: result.nodes)
        do {
            try workspace.subscriptions.insert(subscription)
        } catch {
            InlineSubscription.remove(url, in: workspace.root)
            throw error
        }
        print("\(subscription.id.uuidString) (\(result.nodes.count) nodes)")
        if result.skippedCount > 0 { print(DisplayText.importSummary(result)) }
        return 0
    }

    private static func updateSubscriptions(_ workspace: SafarierWorkspace, _ args: ParsedArguments) throws -> Int32 {
        let subscriptions: [Subscription]
        if args.positionals.isEmpty {
            subscriptions = try workspace.subscriptions.all()
        } else {
            let id = try args.positionalUUID(0, name: "SUBSCRIPTION_ID")
            guard let subscription = try workspace.subscriptions.record(id: id) else {
                throw CLIError(L10n.text("找不到 subscription %@", id.uuidString))
            }
            subscriptions = [subscription]
        }
        var updated = 0
        for var subscription in subscriptions {
            var result = SubscriptionParseResult(nodes: [])
            try waitForMainActorTask {
                result = try await SubscriptionFetcher().fetchResult(from: subscription.url)
            }
            // 订阅这次返回的内容里没有节点（服务器偶尔返回空内容）：不拿空列表覆盖已有节点。
            if result.nodes.isEmpty, !subscription.nodes.isEmpty {
                printError(L10n.text("%@：这次没有拿到节点，保留原来的 %lld 个节点", subscription.name, subscription.nodes.count))
                continue
            }
            subscription.nodes = result.nodes
            subscription.updatedAt = Date()
            try workspace.subscriptions.update(subscription)
            updated += 1
            let skipped = result.skippedCount > 0 ? L10n.text("（%@）", DisplayText.importSummary(result)) : ""
            print(L10n.text("已更新 %@：%lld nodes", subscription.name, result.nodes.count) + skipped)
        }
        if subscriptions.isEmpty { print(L10n.text("（空）")) }
        return updated == 0 && !subscriptions.isEmpty ? 1 : 0
    }

    private static func listNodes(_ workspace: SafarierWorkspace, _ args: ParsedArguments) throws -> Int32 {
        let id = try args.positionalUUID(0, name: "SUBSCRIPTION_ID")
        guard let subscription = try workspace.subscriptions.record(id: id) else { throw CLIError(L10n.text("找不到 subscription %@", id.uuidString)) }
        let rows = subscription.nodes.enumerated().map { index, node in
            ["\(index + 1)", node.type.rawValue, "\(node.server):\(node.serverPort)", node.name]
        }
        printTable(["#", "TYPE", "SERVER", "NAME"], rows)
        return 0
    }

    static func checkModel(_ arguments: ArraySlice<String>) throws -> MacDeviceModel? {
        guard let id = arguments.first else { return nil }
        guard arguments.count == 1, let model = MacDeviceModel.preset(id) else {
            throw CLIError(L10n.text("用法：safarier device check [机型 ID]（见 device list）"))
        }
        return model
    }

    private static func listDevices() -> Int32 {
        let rows = MacDeviceModel.presets.map { model in
            [model.id, "\(model.cpuCores)", "\(model.chip) \(model.gpuCores)C", "\(model.viewportWidth)x\(model.viewportHeight)@\(model.scale)x", model.name]
        }
        printTable(["ID", "CPU", "GPU", "VIEWPORT", "NAME"], rows)
        return 0
    }

    private static func displayDate(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }

    // MARK: - launch / probe

    private static func listExtensions(_ workspace: SafarierWorkspace) throws -> Int32 {
        let records = try workspace.extensionRecords()
        guard !records.isEmpty else { print(L10n.text("（空）")); return 0 }
        printTable(["ID", "NAME", "VERSION", "MANIFEST", "ENABLED"], records.map {
            [$0.id.uuidString, $0.name, $0.version, String($0.manifestVersion), String($0.isEnabled)]
        })
        return 0
    }

    private static func addExtension(_ workspace: SafarierWorkspace, _ args: ParsedArguments) throws -> Int32 {
        let path = try args.positional(0, name: "PATH")
        guard args.value("--profile") == nil else {
            throw CLIError(L10n.text("扩展不再按环境启用。请移除 --profile，导入后在「扩展管理」中全局开启。"))
        }
        let record = try workspace.importExtension(from: URL(fileURLWithPath: path))
        print(L10n.text("已安装扩展 %@ %@（%@）", record.name, record.version, record.id.uuidString))
        return 0
    }

    private static func removeExtension(_ workspace: SafarierWorkspace, _ args: ParsedArguments) throws -> Int32 {
        let name = try args.positional(0, name: "NAME")
        let record = try workspace.removeExtension(name: name)
        print(L10n.text("已删除扩展 %@", record.name))
        try workspace.cleanUpUnusedExtensionPackages()
        return 0
    }

    private static func launch(_ workspace: SafarierWorkspace, _ args: ParsedArguments, probe: Bool) throws -> Int32 {
        let id = try args.positionalUUID(0, name: "PROFILE_ID")
        guard let profile = try workspace.profiles.record(id: id) else { throw CLIError(L10n.text("找不到 profile %@", id.uuidString)) }
        guard !workspace.isRunning(id) else { throw CLIError(L10n.text("profile %@ 已经在运行", profile.name)) }
        let url = try args.value("--url").map(parseURL)
        let spiOverride = try args.spi()

        if probe {
            return try runProbe(workspace.runnerSpec(for: profile, url: url, probe: true, spiOverride: spiOverride))
        }
        let pid = try workspace.launch(profile, url: url, spiOverride: spiOverride, background: args.flag("--background"))
        print(L10n.text("已启动 %@，pid %d，日志 %@", profile.name, pid, workspace.runnerLogURL(for: profile.id).path))
        return 0
    }

    /// 探针要等结果，所以直接起子进程并转发它的 stdout/stderr。
    private static func runProbe(_ spec: RunnerLaunchSpec) throws -> Int32 {
        let process = Process()
        process.executableURL = RunnerLauncher.currentExecutableURL()
        process.arguments = spec.arguments()
        process.environment = spec.environment(inheriting: ProcessInfo.processInfo.environment)
        process.standardInput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    // MARK: - helpers

    static func parseURL(_ raw: String) throws -> URL {
        guard let url = URL(string: raw), url.scheme != nil else {
            throw CLIError(L10n.text("--url 不是合法 URL：%@", raw))
        }
        return url
    }

    /// CLI 不跑 NSApplication，所以手动转主 RunLoop，等 @MainActor 异步任务结束。
    static func waitForMainActorTask(_ body: @escaping @MainActor () async throws -> Void) throws {
        final class Box: @unchecked Sendable { var result: Result<Void, Error>? }
        let box = Box()
        Task { @MainActor in
            do {
                try await body()
                box.result = .success(())
            } catch {
                box.result = .failure(error)
            }
        }
        while box.result == nil {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.1))
        }
        try box.result?.get()
    }

    static func printTable(_ header: [String], _ rows: [[String]]) {
        guard !rows.isEmpty else {
            print(L10n.text("（空）"))
            return
        }
        let all = [header] + rows
        let widths = header.indices.map { column in all.map { $0[column].count }.max() ?? 0 }
        for row in all {
            print(row.enumerated().map { $1.padding(toLength: widths[$0], withPad: " ", startingAt: 0) }
                .joined(separator: "  ")
                .trimmingCharacters(in: .whitespaces))
        }
    }

    static func printError(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }
}

struct CLIError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

/// `--key value` 选项、无值开关（flags）和位置参数。
struct ParsedArguments {
    private(set) var positionals: [String] = []
    private var options: [String: [String]] = [:]
    private var flags: Set<String> = []

    init<S: Sequence>(_ arguments: S, flags knownFlags: Set<String> = []) throws where S.Element == String {
        var iterator = arguments.makeIterator()
        while let arg = iterator.next() {
            if knownFlags.contains(arg) {
                flags.insert(arg)
            } else if arg.hasPrefix("--") {
                guard let value = iterator.next() else { throw CLIError(L10n.text("%@ 缺少参数值", arg)) }
                options[arg, default: []].append(value)
            } else {
                positionals.append(arg)
            }
        }
    }

    func value(_ key: String) -> String? { options[key]?.last }
    func values(_ key: String) -> [String] { options[key] ?? [] }
    func flag(_ key: String) -> Bool { flags.contains(key) }

    func required(_ key: String) throws -> String {
        guard let value = value(key), !value.isEmpty else { throw CLIError(L10n.text("缺少 %@", key)) }
        return value
    }

    /// `--spi` 没给时返回 nil。
    func spi() throws -> SPIFeatures? {
        guard let raw = value("--spi") else { return nil }
        do {
            return try SPIFeatures(parsing: raw)
        } catch {
            throw CLIError(L10n.text("--spi 只能是 default、none、all，或 afp、tz、webrtc、safari、webgpu、fontlist 的逗号组合：%@", raw))
        }
    }

    func positionalUUID(_ index: Int, name: String) throws -> UUID {
        guard positionals.indices.contains(index) else { throw CLIError(L10n.text("缺少 %@", name)) }
        guard let id = UUID(uuidString: positionals[index]) else {
            throw CLIError(L10n.text("%@ 不是合法 UUID：%@", name, positionals[index]))
        }
        return id
    }

    func positional(_ index: Int, name: String) throws -> String {
        guard positionals.indices.contains(index), !positionals[index].isEmpty else {
            throw CLIError(L10n.text("缺少 %@", name))
        }
        return positionals[index]
    }
}
