import AppKit
import WebKit
import SafarierCore
import SafarierNetwork
import SafarierWebKit

/// Runner 进程入口：一个进程只服务一个 profile。
@MainActor
enum RunnerMain {
    /// 进程存活期间一直持有，退出（含崩溃）时内核自动释放。
    private static var lock: ProfileLock?
    private static var controller: AnyObject?
    private static var signalSources: [DispatchSourceSignal] = []
    /// 绑定订阅节点时由这个 Runner 拉起的 sing-box。atexit 和信号处理里要用，所以不隔离到主线程。
    nonisolated(unsafe) private static var singbox: (manager: SingboxProcessManager, profileID: UUID)?

    private static func configurationFactory(credentials: any CredentialStore, features: SPIFeatures,
                                             diagnostics: SPIDiagnostics, workspace: SafarierWorkspace?) -> WebViewConfigurationFactory {
        let privacy = CompositePrivacyAdapter([
            PublicAPIPrivacyAdapter(),
            SPIPrivacyAdapter(features: features, diagnostics: diagnostics),
        ])
        return WebViewConfigurationFactory(credentials: credentials, privacy: privacy, extensionWorkspace: workspace)
    }

    /// CLI 自身就是独立进程。显示配置必须早于 WebKit 工厂；不进入档案、出站或扩展启动路径。
    static func checkDevice(_ model: MacDeviceModel?) throws -> Never {
        let profile = Profile(name: "device check", mode: .ephemeral, deviceModel: model?.id)
        let diagnostics = SPIDiagnostics()
        let check = DeviceCheck(model: model, diagnostics: diagnostics)
        let factory = configurationFactory(credentials: InMemoryCredentialStore(), features: profile.spi,
                                           diagnostics: diagnostics, workspace: nil)
        let output = try factory.make(profile: profile, proxy: nil)
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        check.measureWindow(profile: profile, output: output, diagnostics: diagnostics)
        let probe = ProbeController(profile: profile, mode: .device(check), output: output,
                                    spiFeatures: profile.spi, diagnostics: diagnostics)
        controller = probe
        probe.start()
        app.run()
        exit(1)
    }

    static func start(arguments: [String]) -> Never {
        // Manager 把 stdout 重定向到日志文件；改成行缓冲，否则进程被结束时最后的输出会丢。
        setvbuf(stdout, nil, _IOLBF, 0)
        do {
            let spec = try RunnerLaunchSpec.parse(arguments, environment: ProcessInfo.processInfo.environment)
            let workspace = try SafarierWorkspace.default()
            let snapshot = try workspace.profiles.organizedProfiles()
            guard let profile = snapshot.profiles.first(where: { $0.id == spec.profileID }) else {
                fail(L10n.text("找不到 profile %@", spec.profileID.uuidString))
            }
            try profile.validate()
            lock = try ProfileLock.acquire(profileID: profile.id, in: workspace.locksDirectory)
            installTerminationCleanup()
            let diagnostics = SPIDiagnostics.standardError()

            // 屏幕能力是进程级的，要赶在 WebKit 第一次收集屏幕属性（第一个 WKWebView 创建）之前装好。
            let displayState = profile.deviceModel.flatMap(MacDeviceModel.preset)
                .map { DeviceSimulation.installDisplayOverride(for: $0, diagnostics: diagnostics) }

            // 出站：统一按 profile.outbound 分派；代理/节点/本机直连分别经 WebKit 或环境专属 sing-box 通道出网。
            var effectiveProfile = profile
            var proxy: ProxySettings?
            var outbound: [String: Any] = ["kind": "direct"]
            var outboundDescription = L10n.text("直连")
            var proxyType: String?
            var nodeHint: String?

            switch profile.outbound {
            case .direct(let bypassSystemProxy):
                if bypassSystemProxy {
                    let target = try LocalNetworkInterfaceResolver.resolveCurrent()
                    guard let activeDNS = LocalNetworkInterfaceResolver.sanitizedDirectDNSServers(target.dnsServers).first else {
                        throw LocalNetworkDirectError.noUsableDNSServer
                    }
                    let local = try startSingbox(profileID: profile.id, workspace: workspace) {
                        try $0.startLocalDirect(
                            profileID: profile.id,
                            target: LocalDirectNetworkTarget(interfaceName: target.interfaceName, dnsServers: [activeDNS])
                        )
                    }
                    effectiveProfile.setOutbound(.proxy(local.proxy.id))
                    proxy = local.proxy
                    outbound = [
                        "kind": "localDirect",
                        "interface": target.interfaceName,
                        "dns": [activeDNS],
                        "singboxPID": local.pid,
                        "localProxy": "\(local.proxy.host):\(local.proxy.port)",
                    ]
                    outboundDescription = L10n.text("本机网络（%@）", target.interfaceName)
                    FileHandle.standardError.write(Data("[proxy] local-direct interface=\(target.interfaceName) dns=\(activeDNS)\n".utf8))
                }

            case .privateProxy(let privateProxy):
                proxyType = DisplayText.proxyKind(privateProxy.kind)
                proxy = privateProxy.settings(for: profile.id)
                outbound = ["kind": "privateProxy", "name": privateProxy.host]
                outboundDescription = L10n.text("环境代理（%@ %@:%lld）", privateProxy.kind.rawValue, privateProxy.host, privateProxy.port)

            case .proxy(let proxyID):
                proxy = try workspace.proxies.record(id: proxyID)
                if let saved = proxy {
                    proxyType = DisplayText.proxyKind(saved.kind)
                    outbound = ["kind": "proxy", "name": saved.name]
                    outboundDescription = L10n.text("代理「%@」（%@ %@:%lld）", saved.name, saved.kind.rawValue, saved.host, saved.port)
                    if let chain = try ProxyChainBuilder.resolve(saved, in: workspace, credentials: workspace.credentialStore) {
                        let local = try startSingbox(profileID: profile.id, workspace: workspace) {
                            try $0.start(profileID: profile.id, chain: chain)
                        }
                        effectiveProfile.proxyID = local.proxy.id
                        proxy = local.proxy
                        outbound = [
                            "kind": "proxyChain", "entry": chain.entryName, "exit": chain.exitName,
                            "singboxPID": local.pid, "localProxy": "\(local.proxy.host):\(local.proxy.port)",
                        ]
                        outboundDescription = "\(chain.entryName) → \(chain.exitName)（链式代理）"
                    }
                }

            case .customSingbox(let json):
                let local = try startSingbox(profileID: profile.id, workspace: workspace) {
                    try $0.start(profileID: profile.id, outboundJSON: json)
                }
                effectiveProfile.customOutboundJSON = nil
                effectiveProfile.proxyID = local.proxy.id
                proxy = local.proxy
                outbound = ["kind": "customSingbox", "singboxPID": local.pid, "localProxy": "\(local.proxy.host):\(local.proxy.port)"]
                outboundDescription = L10n.text("自定义代理（经 sing-box）")

            case .subscriptionNode:
                if let bound = try workspace.boundNode(for: profile) {
                    proxyType = DisplayText.nodeType(bound.node.type)
                    nodeHint = bound.node.name
                    let local = try startSingbox(profileID: profile.id, workspace: workspace) {
                        try $0.start(profileID: profile.id, node: bound.node)
                    }
                    effectiveProfile.proxyID = local.proxy.id
                    proxy = local.proxy
                    outbound = [
                        "kind": "subscriptionNode",
                        "subscription": bound.subscription.name,
                        "node": bound.node.name,
                        "protocol": bound.node.type.rawValue,
                        "singboxPID": local.pid,
                        "localProxy": "\(local.proxy.host):\(local.proxy.port)",
                    ]
                    outboundDescription = bound.node.type == .mieru
                        ? L10n.text("订阅「%@」节点「%@」（经 Mieru）", bound.subscription.name, bound.node.name)
                        : L10n.text("订阅「%@」节点「%@」（经 sing-box）", bound.subscription.name, bound.node.name)
                }
            }

            let startup = try startupCredentials(profile: effectiveProfile, proxy: proxy, source: workspace.credentialStore)

            // 原生引擎接口只在 profile（或本次 --spi）显式开启时才碰；公开适配器先写结论，SPI 适配器再覆盖。
            var spiFeatures = spec.spiOverride ?? profile.spi

            // 语言 / 时区跟随代理：按出口 IP 的国家定下语言和时区，再交给工厂。
            var resolvedGeo: ProxyGeoResult?
            if profile.followProxyLanguages || profile.followProxyTimeZone {
                // 重新启动过的 Runner 直接使用上一次的解析结果，用完清掉环境变量，不再传给子进程。
                let resolved = resolveFollowProxy(proxy: proxy, password: startup.password, nodeHint: nodeHint)
                resolvedGeo = resolved
                for key in ProcessInfo.processInfo.environment.keys where key.hasPrefix("SAFARIER_GEO_") { unsetenv(key) }
                if let resolved {
                    outbound["geo"] = [
                        "country": resolved.countryCode, "languages": resolved.languages,
                        "timeZone": resolved.timeZoneIdentifier, "source": "\(resolved.source)",
                    ]
                    if profile.followProxyTimeZone {
                        effectiveProfile.timeZoneIdentifier = resolved.timeZoneIdentifier
                        spiFeatures.insert(.engineTimeZone)
                    }
                } else {
                    if profile.followProxyTimeZone { effectiveProfile.timeZoneIdentifier = nil }
                    FileHandle.standardError.write(Data("[geo] 跟随代理没能确定出口国家，未解析的区域设置沿用系统\n".utf8))
                }
            }
            effectiveProfile.languages = profile.resolvedLanguages(
                proxyLanguages: resolvedGeo?.languages, proxyTimeZone: resolvedGeo?.timeZoneIdentifier
            )
            // 语言必须在进程启动时生效，包括手动 run 和「只跟随代理时区」的入口。
            // 参数已经是目标值时不再重试，由工厂报告实际 AppleLanguages 是否生效。
            let currentLanguages = UserDefaults.standard.stringArray(forKey: "AppleLanguages") ?? []
            if !effectiveProfile.languages.isEmpty, currentLanguages != effectiveProfile.languages,
               spec.languages != effectiveProfile.languages {
                relaunch(arguments: arguments, languages: effectiveProfile.languages,
                         timeZoneIdentifier: effectiveProfile.timeZoneIdentifier, resolved: resolvedGeo)
            }
            let factory = configurationFactory(credentials: startup.store, features: spiFeatures,
                                               diagnostics: diagnostics, workspace: workspace)
            var output = try factory.make(profile: effectiveProfile, proxy: proxy)
            if let displayState { output.report.set(displayState, for: .displayCapabilities) }

            let app = NSApplication.shared
            if spec.probe {
                app.setActivationPolicy(.prohibited)
                let probe = ProbeController(
                    profile: effectiveProfile,
                    mode: .profile(spec, adapter: factory.privacy.identifier, outbound: outbound),
                    output: output,
                    spiFeatures: spiFeatures,
                    diagnostics: diagnostics
                )
                controller = probe
                probe.start()
            } else {
                app.setActivationPolicy(.regular)
                app.mainMenu = BrowserMenu.make()
                let session = BrowserSession(profile: effectiveProfile, output: output, outboundDescription: outboundDescription, diagnostics: diagnostics, workspace: workspace)
                let number = snapshot.numbers[profile.id]
                session.dockIcon = dockIcon(NSImage(named: "AppIcon") ?? app.applicationIconImage, number: number)
                let info = spec.showProfileInfo ? ProfileStartInfo(profile: effectiveProfile, number: number,
                    organization: snapshot.organization, proxyType: proxyType ?? outboundDescription,
                    geo: resolvedGeo) : nil
                controller = session
                app.delegate = session
                session.scheduleStart(urls: spec.startURLs, background: spec.background, info: info)
                recordLastIP(profile: profile, proxy: proxy, password: startup.password, resolvedIP: resolvedGeo?.exitIP,
                             workspace: workspace, info: info)
            }
            app.run()
            exit(0)
        } catch let error as CredentialStoreError {
            let reason = error.accessDenied
                ? L10n.text("无法读取代理密码，请在「修改代理」或「代理管理」中重新填写并保存。")
                : DisplayText.describe(error)
            fail(L10n.text("Runner 启动失败：%@", reason))
        } catch let error as ProxyConnectionError {
            fail(L10n.text("Runner 启动失败：%@", error.localizedDescription))
        } catch {
            fail(L10n.text("Runner 启动失败：%@", String(describing: error)))
        }
    }

    /// 每个 Runner 单独合成图标，保留管理器和起始页共用的原图。
    static func dockIcon(_ icon: NSImage, number: Int?) -> NSImage {
        guard let number else { return icon }
        return NSImage(size: NSSize(width: 256, height: 256), flipped: false) { bounds in
            icon.draw(in: bounds)
            let badge = NSRect(x: 16, y: 12, width: 224, height: 88)
            NSColor(srgbRed: 0, green: 0.44, blue: 0.44, alpha: 1).setFill()
            NSBezierPath(roundedRect: badge, xRadius: badge.height / 2, yRadius: badge.height / 2).fill()

            let label = NSAttributedString(string: String(number), attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 74, weight: .medium),
                .foregroundColor: NSColor.white,
            ])
            let size = label.size()
            let scale = min(1, (badge.width - 32) / size.width)
            let transform = NSAffineTransform()
            transform.translateX(by: badge.midX, yBy: badge.midY)
            transform.scale(by: scale)
            transform.concat()
            label.draw(at: NSPoint(x: -size.width / 2, y: -size.height / 2))
            return true
        }
    }

    /// 每个 Runner 仅为当前出口取一次密码。地区查询、WebKit 和上次 IP 使用同一份内存快照。
    static func startupCredentials(profile: Profile, proxy: ProxySettings?, source: any CredentialStore) throws
        -> (store: InMemoryCredentialStore, password: String?) {
        let snapshot = InMemoryCredentialStore()
        guard let proxy, proxy.username?.isEmpty == false else { return (snapshot, nil) }
        let key = profile.privateProxy?.credentialKey(for: profile.id) ?? proxy.credentialKey
        guard let password = try source.password(forKey: key), !password.isEmpty else {
            throw ProxyConnectionError.missingPassword
        }
        try snapshot.setPassword(password, forKey: key)
        return (snapshot, password)
    }

    private static func recordLastIP(profile: Profile, proxy: ProxySettings?, password: String?, resolvedIP: String?,
                                     workspace: SafarierWorkspace, info: ProfileStartInfo?) {
        Task.detached {
            let ip: String
            do {
                if let resolvedIP {
                    ip = resolvedIP
                } else {
                    // ip-api 的 Pro 密钥只留在编辑表单；Runner 没有密钥时仍沿用原来的出口检测。
                    let service = info != nil && profile.ipLookupService != .ipAPI ? profile.ipLookupService : nil
                    let result: ProxyConnectionResult
                    if let proxy {
                        if let service {
                            result = try await ProxyConnectionTester.check(proxy: proxy, password: password, service: service, apiKey: "")
                        } else {
                            result = try await ProxyConnectionTester.check(proxy: proxy, password: password)
                        }
                    } else if profile.outbound == .direct(bypassSystemProxy: false) {
                        result = try await ProxyConnectionTester.systemExit(service: service)
                    } else { throw ProxyConnectionError.connection }
                    ip = result.exitIP
                    await info?.finishLookup(ip, countryCode: result.countryCode, locality: result.locality)
                }
            } catch {
                await info?.finishLookup(nil)
                return // 只在信息页报告失败，保留上次成功的出口。
            }
            do {
                try workspace.profiles.recordLastIP(ip, for: profile.id)
                ProfilesSyncNotification.post(scope: ProfilesSyncNotification.workspaceScope(for: workspace.root))
            } catch {
                FileHandle.standardError.write(Data("[profile] 无法保存上次 IP\n".utf8))
            }
        }
    }

    /// 跟随代理：重新启动过的 Runner 直接用带过来的结果；否则经代理探测出口国家（失败时按节点名推断）。
    private static func resolveFollowProxy(proxy: ProxySettings?, password: String?, nodeHint: String?) -> ProxyGeoResult? {
        let environment = ProcessInfo.processInfo.environment
        if let carried = ProxyGeoResult(relaunchedFrom: environment) { return carried }
        let resolved = ProxyGeoResolver.resolve(proxy: proxy, password: password, nodeHint: nodeHint)
        if let resolved {
            FileHandle.standardError.write(Data("[geo] 出口 \(resolved.countryCode)：语言 \(resolved.languages)，时区 \(resolved.timeZoneIdentifier)（\(resolved.source)）\n".utf8))
        }
        return resolved
    }

    /// 带上新的 `-AppleLanguages`（和跟随代理的 TZ）重新执行自己：先停 sing-box、释放 profile 锁，
    /// 进程号不变，管理器的进程跟踪不受影响。重新启动后的进程从头开始，再起 sing-box、再拿锁。
    private static func relaunch(arguments: [String], languages: [String], timeZoneIdentifier: String?, resolved: ProxyGeoResult?) -> Never {
        stopSingbox()
        lock?.release()
        lock = nil
        if let resolved {
            for (key, value) in resolved.relaunchEnvironment { setenv(key, value, 1) }
        }
        if let timeZoneIdentifier { setenv("TZ", timeZoneIdentifier, 1) }
        let executable = RunnerLauncher.currentExecutableURL().path
        let argv = [executable] + RunnerLaunchSpec.replacingAppleLanguages(languages, in: arguments)
        FileHandle.standardError.write(Data("[geo] 带上 -AppleLanguages \(languages) 重新启动 Runner\n".utf8))
        var cArguments = argv.map { strdup($0) } + [nil]
        execv(executable, &cArguments)
        fail(L10n.text("重新启动 Runner 失败（errno %d）", errno))
    }

    /// 起 sing-box 并等它的本地端口可用。stdout/stderr 进 Runner 自己的日志（级别 warn，不记访问的域名）。
    private static func startSingbox(
        profileID: UUID,
        workspace: SafarierWorkspace,
        start: (SingboxProcessManager) throws -> Int32
    ) throws -> (proxy: ProxySettings, pid: Int32) {
        let manager = SingboxProcessManager(stateDirectory: workspace.singboxDirectory, logHandle: FileHandle.standardError)
        singbox = (manager, profileID)
        let pid = try start(manager)
        let port = try manager.waitUntilReady(profileID: profileID)
        // 写 stderr：探针模式下 stdout 只能有 JSON。
        let executable = manager.runningExecutableURL(for: profileID) ?? manager.executableURL
        FileHandle.standardError.write(Data("[proxy] \(executable.path) pid \(pid) → 127.0.0.1:\(port)\n".utf8))
        let proxy = ProxySettings(name: "sing-box", kind: .socks5, host: SingboxConfigBuilder.defaultInboundAddress, port: port)
        return (proxy, pid)
    }

    /// 结束本 Runner 拉起的 sing-box。会被调用多次（applicationWillTerminate、atexit、信号），只有第一次生效。
    nonisolated static func stopSingbox() {
        guard let (manager, profileID) = singbox else { return }
        singbox = nil
        try? manager.stop(profileID: profileID)
    }

    /// 所有退出路径都要带走 sing-box：exit()（含 NSApp.terminate 和 fail）走 atexit，
    /// SIGTERM/SIGINT/SIGHUP 先清理再按原信号退出（管理器据此区分"被结束"和"出错"）。
    /// SIGKILL 和崩溃拦不住，留下的进程由下次启动或图形管理器按 pid 文件清理。
    private static func installTerminationCleanup() {
        atexit { RunnerMain.stopSingbox() }
        for signalNumber in [SIGTERM, SIGINT, SIGHUP] {
            signal(signalNumber, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .main)
            source.setEventHandler {
                RunnerMain.stopSingbox()
                signal(signalNumber, SIG_DFL)
                raise(signalNumber)
            }
            source.resume()
            signalSources.append(source)
        }
    }

    static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data((message + "\n").utf8))
        exit(1)
    }
}
