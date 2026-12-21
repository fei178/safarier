import Foundation

/// 登录资料保存平台、账号名和密码；旧密码引用及 2FA 密钥由 workspace 凭据文件兼容读取。
public struct ProfilePlatformAccount: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var platform: String
    public var username: String
    public var password: String?
    public var passwordReference: UUID?
    public var twoFactorReference: UUID?

    public init(id: UUID = UUID(), platform: String, username: String = "", password: String? = nil) {
        self.id = id
        self.platform = platform
        self.username = username
        self.password = password
    }

    public var hasPassword: Bool { password?.isEmpty == false || passwordReference != nil }

    public func resolvedPassword(in store: any CredentialStore) async throws -> String {
        if let password, !password.isEmpty { return password }
        guard let reference = passwordReference else { throw ProfileAccountError.missingSecret }
        return try await Self.secret(for: reference, in: store)
    }

    public static func credentialKey(for reference: UUID) -> String {
        "profile-account." + reference.uuidString
    }

    public static func secret(for reference: UUID, in store: any CredentialStore) async throws -> String {
        guard let value = try await store.previewPassword(forKey: credentialKey(for: reference)) else {
            throw ProfileAccountError.missingSecret
        }
        return value
    }

    static let amazonOrders = URL(string: "https://www.amazon.com/gp/css/order-history?ref_=nav_orders_first")!

    /// 同一环境的多个 Amazon 账号共用一个订单页。使用账号 ID，反复打开旧记录时草稿身份不变。
    public var defaultTab: StartupTab? {
        guard let domain = Self.domain(platform), domain == "amazon.com" || domain == "www.amazon.com" else { return nil }
        return StartupTab(id: id, url: Self.amazonOrders)
    }

    public static func domain(_ raw: String) -> String? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !value.isEmpty else { return nil }
        let host = value.hasPrefix("https://") ? String(value.dropFirst(8)) :
            value.hasPrefix("http://") ? String(value.dropFirst(7)) : value
        let domain = host.hasSuffix("/") ? String(host.dropLast()) : host
        let labels = domain.split(separator: ".", omittingEmptySubsequences: false)
        guard domain.utf8.count <= 253, labels.count >= 2, labels.allSatisfy({ part in
            (1...63).contains(part.utf8.count) && part.first != "-" && part.last != "-" &&
                part.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
        }) else { return nil }
        return domain
    }

    public static let presets = [
        "facebook.com", "amazon.com", "linkedin.com", "x.com", "paypal.com", "accounts.google.com",
        "outlook.com", "vinted.fr", "discord.com", "aliexpress.com", "youtube.com", "ebay.com",
        "mail.com", "stripe.com", "payoneer.com", "lazada.com", "shopify.com", "shoplineapp.com",
        "walmart.com", "wish.com", "shopee.com", "etsy.com", "dhgate.com", "alibaba.com",
        "tiktok.com", "instagram.com", "whatsapp.com"
    ]
}

public enum ProfileAccountError: LocalizedError {
    case invalidPlatform, missingSecret
    public var errorDescription: String? {
        switch self {
        case .invalidPlatform: return L10n.text("请输入有效的平台域名。")
        case .missingSecret: return L10n.text("账号凭据不可用，请重新填写。")
        }
    }
}
