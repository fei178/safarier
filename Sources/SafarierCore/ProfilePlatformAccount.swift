import Foundation

/// 登录资料只保存平台、账号名和钥匙串引用。复制环境可共用不可变引用，修改时生成新引用。
public struct ProfilePlatformAccount: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var platform: String
    public var username: String
    public var passwordReference: UUID?
    public var twoFactorReference: UUID?

    public init(id: UUID = UUID(), platform: String, username: String = "") {
        self.id = id
        self.platform = platform
        self.username = username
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
