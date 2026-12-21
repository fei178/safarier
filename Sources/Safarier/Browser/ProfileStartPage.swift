import SwiftUI
import SafarierCore
import SafarierNetwork
import SafarierWebKit

/// 启动时的环境快照。出口只使用本次 Runner 的探测结果，不把历史 IP 或节点名推断当作实测值。
@MainActor
final class ProfileStartInfo: ObservableObject {
    enum Exit: Equatable { case checking, unavailable, address(String, location: String) }
    @Published private(set) var exit: Exit = .checking
    @Published var profile: Profile
    let number: Int?
    let group: String
    let tags: [String]
    let proxyType: String
    let started: String = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.string(from: Date())
    }()

    init(profile: Profile, number: Int?, organization: ProfileOrganization, proxyType: String, geo: ProxyGeoResult?) {
        self.profile = profile
        self.number = number
        group = organization.groups.first { $0.id == profile.groupID }?.name ?? L10n.text("未分组")
        tags = profile.tagIDs.compactMap { id in organization.tags.first { $0.id == id }?.name }
        self.proxyType = proxyType
        if let geo, case .lookup = geo.source, let ip = geo.exitIP {
            finishLookup(ip, countryCode: geo.countryCode, locality: geo.locality)
        }
    }

    func finishLookup(_ ip: String?, countryCode: String? = nil, locality: String? = nil) {
        guard let ip else { exit = .unavailable; return }
        let country = countryCode.flatMap { Locale.current.localizedString(forRegionCode: $0) }
        exit = .address(ip, location: [country, locality].compactMap { $0 }.joined(separator: " / "))
    }
}

struct ProfileStartPage: View {
    @ObservedObject var info: ProfileStartInfo
    let credentials: any CredentialStore
    let userAgent: String?
    let applicationName: String?
    let open: (URL) -> Void
    @Environment(\.colorScheme) private var scheme
    private var ink: Color { scheme == .dark ? .primary : Color(red: 0.12, green: 0.15, blue: 0.25) }
    private var muted: Color { scheme == .dark ? .secondary : Color(red: 0.41, green: 0.44, blue: 0.51) }
    private var link: Color { scheme == .dark ? .accentColor : Color(red: 0.15, green: 0.30, blue: 0.94) }
    private var profile: Profile { info.profile }
    private static let sites = [("BrowserScan", "https://browserscan.net/"), ("BrowserLeaks", "https://browserleaks.com/"),
                                ("IP2Location", "https://www.ip2location.com/"), ("CKIP", "https://ckip.net/")]

    var body: some View {
        ScrollView {
            VStack(spacing: 36) {
                banner
                VStack(alignment: .leading, spacing: 0) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 12) { diagnostics }
                        VStack(spacing: 10) { diagnostics }
                    }.frame(maxWidth: .infinity).padding(.top, 6)
                    heading("账号信息")
                    accounts
                    heading("指纹信息")
                    fingerprint
                }
                .padding(18).frame(maxWidth: 1320).foregroundStyle(ink).tint(ink)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 18))
                .shadow(color: .indigo.opacity(0.05), radius: 16, y: 4)
                .padding(.horizontal, 12).padding(.bottom, 32)
            }
        }.font(.system(size: 14)).scrollIndicators(.hidden)
            .background(scheme == .dark ? Color(nsColor: .windowBackgroundColor) : Color(red: 0.94, green: 0.96, blue: 0.995))
    }

    @ViewBuilder private var diagnostics: some View {
        Text("查看浏览器评分").foregroundStyle(muted)
        HStack(spacing: 14) {
            ForEach(Self.sites, id: \.0) { name, site in
                Button { open(URL(string: site)!) } label: {
                    HStack(spacing: 4) {
                        Group {
                            switch name {
                            case "BrowserScan": Image(systemName: "viewfinder.circle.fill")
                            case "BrowserLeaks": Image(systemName: "touchid")
                            case "IP2Location": Text(verbatim: "IP").font(.system(size: 10, weight: .bold))
                                .foregroundStyle(.white).frame(width: 15, height: 15).background(.blue, in: RoundedRectangle(cornerRadius: 2))
                            default: Text(verbatim: "K").bold().foregroundStyle(.green)
                            }
                        }.frame(width: 15, height: 15).accessibilityHidden(true)
                        Text(verbatim: name).underline().fontWeight(.medium).foregroundStyle(link)
                    }
                }.buttonStyle(.plain)
            }
        }
    }

    private var banner: some View {
        VStack(spacing: 8) {
            HStack(spacing: 12) {
                Path { pin in
                    pin.addArc(center: CGPoint(x: 14, y: 14), radius: 13, startAngle: .degrees(135), endAngle: .degrees(405), clockwise: false)
                    pin.addLine(to: CGPoint(x: 14, y: 33))
                    pin.closeSubpath()
                    pin.addEllipse(in: CGRect(x: 8, y: 8, width: 12, height: 12))
                }.stroke(.white, style: StrokeStyle(lineWidth: 2.5, lineJoin: .round))
                    .frame(width: 28, height: 34).accessibilityHidden(true)
                switch info.exit {
                case .checking: Text("正在检测出口 IP…")
                case .unavailable: Text("未能获取本次出口 IP")
                case .address(let ip, _):
                    Text(verbatim: ip).monospacedDigit().textSelection(.enabled).lineLimit(2).multilineTextAlignment(.center)
                    AccountCopyButton("复制 IP") { ip }.font(.system(size: 17, weight: .medium))
                        .padding(10).background(.white.opacity(0.13), in: Circle())
                }
            }.font(.system(size: 30, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.45)
            if case .address(_, let location) = info.exit, !location.isEmpty {
                Text(verbatim: location).font(.system(size: 15, weight: .medium)).lineLimit(2).multilineTextAlignment(.center)
            }
        }.foregroundStyle(.white).tint(.white).padding(.horizontal, 14).frame(maxWidth: .infinity).frame(height: 130)
            .background {
                GeometryReader { frame in
                    Image(systemName: "touchid").font(.system(size: 62)).foregroundStyle(.white.opacity(0.07))
                        .frame(width: 102, height: 102).background(.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 16))
                        .rotationEffect(.degrees(13)).position(x: frame.size.width * 0.31, y: 93)
                }
                Canvas { context, size in
                    var pattern = Path()
                    for side in [0.0, size.width - 260] {
                        for x in stride(from: side, to: side + 260, by: 21) {
                            for y in stride(from: 8, to: size.height, by: 21) {
                                pattern.addEllipse(in: CGRect(x: x, y: y, width: 10, height: 10))
                            }
                        }
                    }
                    context.fill(pattern, with: .color(.white.opacity(0.028)))
                }
            }.clipped()
            .background(LinearGradient(colors: [Color(red: 0.12, green: 0.24, blue: 0.74), Color(red: 0.12, green: 0.27, blue: 0.84)], startPoint: .top, endPoint: .bottom))
    }

    @ViewBuilder private var accounts: some View {
        let numberID = [info.number.map(String.init), String(profile.id.uuidString.prefix(8))].compactMap { $0 }.joined(separator: "/")
        pairedRow(shaded: true) {
            field("名称", profile.name)
            field("启动时间", info.started)
        }
        pairedRow { field("分组", info.group); field("环境编号/ID", numberID).help(profile.id.uuidString) }
        ForEach(Array(profile.accounts.enumerated()), id: \.element.id) { index, account in
            row(shaded: index.isMultiple(of: 2)) {
                field(LocalizedStringKey(L10n.text("平台 %lld", index + 1))) {
                    PlatformIcon(domain: account.platform)
                    Text(verbatim: account.platform).textSelection(.enabled)
                }
            }
            row(shaded: !index.isMultiple(of: 2)) {
                field(LocalizedStringKey(L10n.text("账号 %lld", index + 1))) {
                    Text(verbatim: account.username.isEmpty ? "—" : account.username).textSelection(.enabled)
                    if !account.username.isEmpty { AccountCopyButton("复制账号") { account.username } }
                }
            }
            row(shaded: index.isMultiple(of: 2)) {
                field(LocalizedStringKey(L10n.text("2FA验证码 %lld", index + 1))) {
                    if let ref = account.twoFactorReference { AccountCodeView(reference: ref, credentials: credentials).id(ref) }
                    else { Text("未设置密钥").foregroundStyle(.secondary) }
                }
            }
        }
        let even = profile.accounts.count.isMultiple(of: 2)
        pairedRow(shaded: even) { field("代理类型", info.proxyType); field("IP 查询渠道", profile.ipLookupService.rawValue) }
        row(shaded: !even) { field("备注", profile.notes) }
        row(shaded: even) { field("标签", info.tags.joined(separator: " · ")) }
    }

    @ViewBuilder private var fingerprint: some View {
        let device = profile.deviceModel.flatMap(MacDeviceModel.preset)
        row(shaded: true) { field("内核版本", SafarierWebKitInfo.systemWebKitVersion.map { "WebKit \($0)" } ?? "WebKit") }
        let os = ProcessInfo.processInfo.operatingSystemVersion
        row { field("操作系统", "macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)") }
        row(shaded: true) {
            if let userAgent { field("User Agent", userAgent) }
            else { field("User Agent 后缀", applicationName ?? L10n.text("跟随系统")) }
        }
        row { field("语言", (profile.languages.isEmpty ? Locale.preferredLanguages : profile.languages).joined(separator: ", ")) }
        row(shaded: true) { field("时区", profile.timeZoneIdentifier ?? TimeZone.current.identifier) }
        row { field("机型", device?.name ?? L10n.text("跟随系统")) }
    }

    private func heading(_ title: LocalizedStringKey) -> some View {
        HStack(spacing: 5) {
            Rectangle().fill(Color(red: 0.64, green: 0.72, blue: 1)).frame(width: 4, height: 18)
            Text(title).fontWeight(.medium)
        }.padding(.top, 26).padding(.bottom, 16)
    }

    private func pairedRow<Content: View>(shaded: Bool = false, @ViewBuilder _ content: () -> Content) -> some View {
        row(shaded: shaded) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 20) { content() }.frame(minWidth: 640)
                VStack(alignment: .leading, spacing: 12) { content() }
            }
        }
    }

    private func row<Content: View>(shaded: Bool = false, @ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 12) { content() }
            .padding(.vertical, 9).padding(.horizontal, 10).frame(maxWidth: .infinity, minHeight: 41, alignment: .leading)
            .background(shaded ? Color.indigo.opacity(scheme == .dark ? 0.14 : 0.038) : .clear, in: RoundedRectangle(cornerRadius: 6))
    }

    private func field(_ label: LocalizedStringKey, _ value: String) -> some View {
        field(label) { Text(verbatim: value.isEmpty ? "--" : value).textSelection(.enabled) }
    }

    private func field<Content: View>(_ label: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 30) {
            Text(label).foregroundStyle(muted).frame(width: 101, alignment: .trailing)
            HStack(spacing: 6) { content() }.frame(maxWidth: .infinity, alignment: .leading)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct AccountCodeView: View {
    let reference: UUID
    let credentials: any CredentialStore
    @State private var generator: AccountTOTP?
    @State private var error: String?

    var body: some View {
        Group {
            if let generator {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let result = generator.value(at: context.date)
                    HStack(spacing: 10) {
                        HStack(spacing: 2) {
                            Text(verbatim: result.code).textSelection(.enabled)
                            Text(verbatim: "(\(result.remaining)s)").foregroundStyle(.blue)
                        }.monospacedDigit().fontWeight(.medium)
                        AccountCopyButton("复制验证码", sensitive: true) { generator.value(at: Date()).code }
                    }
                }
            } else if let error { Text(error).foregroundStyle(.secondary) }
            else { ProgressView().controlSize(.small) }
        }.task(id: reference) {
            do {
                let key = try await ProfilePlatformAccount.secret(for: reference, in: credentials)
                generator = AccountTOTP(storedKey: key)
                if generator == nil { error = L10n.text("请检查 Base32 密钥或 6 位、30 秒的 TOTP 配置链接。") }
            } catch { if !Task.isCancelled { self.error = L10n.text("无法读取 2FA 密钥。") } }
        }
    }
}
