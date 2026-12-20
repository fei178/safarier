import Foundation
import Darwin
import SafarierCore

public struct ProxyConnectionResult: Equatable, Sendable {
    public let exitIP: String
    public let countryCode: String?
    public let locality: String?
    public let duration: TimeInterval
    public let testedAt: Date

    public init(exitIP: String, duration: TimeInterval, testedAt: Date = Date(), countryCode: String? = nil, locality: String? = nil) {
        self.exitIP = exitIP
        self.countryCode = countryCode
        self.locality = locality
        self.duration = duration
        self.testedAt = testedAt
    }
}

public enum ProxyConnectionError: Error, LocalizedError {
    case missingPassword
    case missingIPAPIKey
    case proxyDNS
    case targetDNS
    case connection
    case authentication
    case handshake
    case timeout
    case tls
    case http(Int)
    case invalidResponse
    case transfer(Int32)

    public var errorDescription: String? {
        switch self {
        case .missingPassword: return L10n.text("没有找到代理认证密码，请编辑代理并重新保存密码。")
        case .missingIPAPIKey: return L10n.text("请输入 ip-api Pro 密钥以使用 HTTPS 查询。")
        case .proxyDNS: return L10n.text("无法解析代理服务器地址。")
        case .targetDNS: return L10n.text("无法解析测试站点地址。")
        case .connection: return L10n.text("无法连接代理服务器，请检查地址、端口及服务是否开启。")
        case .authentication: return L10n.text("代理认证失败，请检查用户名和密码。")
        case .handshake: return L10n.text("SOCKS5 握手或认证失败，请检查协议和认证信息。")
        case .timeout: return L10n.text("连接测试超时，代理或测试站点没有及时响应。")
        case .tls: return L10n.text("HTTPS 握手或证书校验失败。")
        case .http(let status): return L10n.text("测试站点返回 HTTP %lld，未确认 HTTPS 访问成功。", status)
        case .invalidResponse: return L10n.text("测试响应无效，无法确认出口 IP。")
        case .transfer(let code): return L10n.text("代理传输失败（错误码 %lld），未回退直连。", Int(code))
        }
    }
}

public enum ProxyConnectionTester {
    public static let endpoint = URL(string: "https://www.cloudflare.com/cdn-cgi/trace")!
    public static let timeout: TimeInterval = 15
    public typealias Test = @Sendable (ProxySettings, String?) async throws -> ProxyConnectionResult

    public static func check(proxy: ProxySettings, password: String?) async throws -> ProxyConnectionResult {
        try await check(proxy: proxy, password: password, target: endpoint, certificate: nil, timeout: timeout)
    }

    public static func check(proxy: ProxySettings, password: String?, service: IPLookupService, apiKey: String) async throws -> ProxyConnectionResult {
        let url = try lookupURL(service: service, apiKey: apiKey)
        return try await check(proxy: proxy, password: password, target: url, certificate: nil, timeout: timeout, service: service)
    }

    static func lookupURL(service: IPLookupService, apiKey: String) throws -> URL {
        switch service {
        case .ip2Location:
            return URL(string: "https://api.ip2location.io/")!
        case .ipAPI:
            let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { throw ProxyConnectionError.missingIPAPIKey }
            return URL(string: "https://pro.ip-api.com/json/")!.appending(queryItems: [
                URLQueryItem(name: "fields", value: "status,query"), URLQueryItem(name: "key", value: key)
            ])
        case .ipFoxy:
            return URL(string: "https://api.ipfoxy.com/sys/config/ip/get-visitor-ip")!
        }
    }

    /// 测试可注入本地 HTTPS 服务和专用 CA；产品入口始终使用系统证书校验和固定测试目标。
    static func check(proxy: ProxySettings, password: String?, target: URL, certificate: URL?, timeout: TimeInterval,
                      service: IPLookupService? = nil) async throws -> ProxyConnectionResult {
        guard proxy.upstream == nil else { throw ProxyChainError.unresolvedChain }
        let worker = Task.detached {
            try run(proxy: proxy, password: password, target: target, certificate: certificate, timeout: timeout, service: service)
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private static func run(proxy: ProxySettings, password: String?, target: URL, certificate: URL?, timeout: TimeInterval,
                            service: IPLookupService?) throws -> ProxyConnectionResult {
        try proxy.validate()
        if proxy.username?.isEmpty == false, password == nil { throw ProxyConnectionError.missingPassword }
        guard target.scheme == "https" else { throw ProxyConnectionError.invalidResponse }
        try Task.checkCancellation()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("safarier-proxy-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let bodyURL = directory.appendingPathComponent("body")
        let metricsURL = directory.appendingPathComponent("metrics")
        guard FileManager.default.createFile(atPath: metricsURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let output = try FileHandle(forWritingTo: metricsURL)
        defer { try? output.close() }
        let input = Pipe()
        defer { try? input.fileHandleForReading.close() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        var arguments = [
            "-q", "-fsS", "--proto", "=https", "--max-time", String(max(0.1, timeout)),
            "--connect-timeout", String(min(8, max(0.1, timeout))), "--max-filesize", "65536",
            "--output", bodyURL.path, "--write-out", "%{http_code}\n%{http_connect}\n%{time_total}\n", "-K", "-",
        ]
        if let certificate { arguments += ["--cacert", certificate.path] }
        process.arguments = arguments
        process.environment = ProxyGeoResolver.curlEnvironment
        process.standardInput = input
        process.standardOutput = output
        // 不显示 curl 原始错误，避免服务端响应或代理地址泄露认证信息。
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
        }
        guard ProxyGeoResolver.writeConfig(Data(ProxyGeoResolver.curlConfig(url: target.absoluteString, proxy: proxy, password: password).utf8), to: input.fileHandleForWriting) else {
            throw ProxyConnectionError.connection
        }
        let deadline = Date().addingTimeInterval(timeout + 2)
        while process.isRunning {
            try Task.checkCancellation()
            guard Date() < deadline else { throw ProxyConnectionError.timeout }
            Thread.sleep(forTimeInterval: 0.05)
        }
        process.waitUntilExit()
        try Task.checkCancellation()
        return try readResult(exitCode: process.terminationStatus, metrics: String(contentsOf: metricsURL, encoding: .utf8),
                              bodyURL: bodyURL, service: service)
    }

    /// 执行与结果判定分开，失败优先分类，只有 HTTPS 成功才读取并验证出口 IP。
    static func readResult(exitCode: Int32, metrics: String, bodyURL: URL, service: IPLookupService? = nil) throws -> ProxyConnectionResult {
        let metrics = metrics.split(separator: "\n")
        let status = metrics.first.flatMap { Int($0) } ?? 0
        let connectStatus = metrics.count > 1 ? Int(metrics[1]) ?? 0 : 0
        if connectStatus == 407 || status == 407 { throw ProxyConnectionError.authentication }
        switch exitCode {
        case 0: break
        case 5: throw ProxyConnectionError.proxyDNS
        case 6: throw ProxyConnectionError.targetDNS
        case 7: throw ProxyConnectionError.connection
        case 28: throw ProxyConnectionError.timeout
        case 35, 51, 58, 60: throw ProxyConnectionError.tls
        case 67: throw ProxyConnectionError.authentication
        case 97: throw ProxyConnectionError.handshake
        case 22: throw ProxyConnectionError.http(status)
        default: throw ProxyConnectionError.transfer(exitCode)
        }
        guard status == 200 else { throw ProxyConnectionError.http(status) }
        guard metrics.count == 3, let duration = Double(metrics[2]), duration.isFinite, duration >= 0,
              let body = try? Data(contentsOf: bodyURL) else {
            throw ProxyConnectionError.invalidResponse
        }
        return try observation(in: body, service: service, duration: duration)
    }

    static func traceIP(in body: String) -> String? {
        body.split(whereSeparator: \.isNewline).first { $0.hasPrefix("ip=") }.map { String($0.dropFirst(3)) }
    }

    /// 仅供显式使用系统网络的环境。配置了代理的环境始终走 check(proxy:password:)。
    public static func systemExitIP() async throws -> String {
        try await systemExit(service: nil).exitIP
    }

    public static func systemExit(service: IPLookupService?) async throws -> ProxyConnectionResult {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = timeout
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let url = try service.map { try lookupURL(service: $0, apiKey: "") } ?? endpoint
        let start = Date()
        let (data, response) = try await session.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw ProxyConnectionError.invalidResponse }
        return try observation(in: data, service: service, duration: Date().timeIntervalSince(start))
    }

    /// IP 和位置必须来自同一份响应，轮换出口不再额外请求一次定位。
    private static func observation(in body: Data, service: IPLookupService?, duration: TimeInterval) throws -> ProxyConnectionResult {
        let address: String?
        var country: String?
        var locality: String?
        if let service {
            guard let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else { throw ProxyConnectionError.invalidResponse }
            switch service {
            case .ip2Location:
                address = json["ip"] as? String
                country = json["country_code"] as? String
                let places = ["region_name", "city_name"].compactMap { json[$0] as? String }.filter { !$0.isEmpty && $0 != "-" }
                if !places.isEmpty { locality = places.joined(separator: " / ") }
            case .ipAPI:
                guard json["status"] as? String == "success" else { throw ProxyConnectionError.invalidResponse }
                address = json["query"] as? String
            case .ipFoxy:
                guard json["code"] as? Int == 0 else { throw ProxyConnectionError.invalidResponse }
                address = (json["data"] as? [String: Any])?["ip"] as? String
            }
        } else {
            let trace = String(decoding: body, as: UTF8.self)
            address = traceIP(in: trace)
            country = ProxyGeoResolver.parse(trace, kind: .cloudflareTrace)?.country
        }
        guard let ip = address?.trimmingCharacters(in: .whitespacesAndNewlines), ProxyStringParser.isIPAddress(ip) else {
            throw ProxyConnectionError.invalidResponse
        }
        return ProxyConnectionResult(exitIP: ip, duration: duration, countryCode: country, locality: locality)
    }
}
