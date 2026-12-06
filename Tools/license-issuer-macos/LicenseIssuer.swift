import CryptoKit
import Foundation

enum LicenseIssuerError: LocalizedError {
    case missingKey(URL)
    case invalidKey
    case wrongKey
    case invalidRequest

    var errorDescription: String? {
        switch self {
        case .missingKey(let url):
            return "找不到签发密钥文件。请检查文件是否存在，或重新选择密钥文件。\n\(url.path)"
        case .invalidKey:
            return "签发密钥格式无效。密钥文件应包含 32 字节 Ed25519 seed 的 Base64 编码。"
        case .wrongKey:
            return "所选密钥与 Safarier 当前验签公钥不匹配。"
        case .invalidRequest:
            return "设备认证串格式无效，请粘贴 Safarier 显示的完整认证串。"
        }
    }
}

enum LicenseIssuer {
    static let requestPrefix = "SAFARIER-DEVICE-1"
    static let licensePrefix = "SAFARIER-LICENSE-1"
    static let issuerPublicKey = "3fBgMp14R6jSuYvgD5TzSbiso3Iguu/9GUZIv2PKUYc="
    static let defaultKeyURL = URL(fileURLWithPath: NSHomeDirectory())
        .appendingPathComponent("Desktop", isDirectory: true)
        .appendingPathComponent(".safarier-license-issuer.key")

    static func issueLicense(for requestCode: String, keyURL: URL) throws -> String {
        let requestParts = requestCode
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ".", omittingEmptySubsequences: false)
        guard requestParts.count == 2,
              requestParts[0] == requestPrefix,
              let deviceKeyData = decodeBase64URL(String(requestParts[1])),
              deviceKeyData.count == 32,
              let _ = try? Curve25519.Signing.PublicKey(rawRepresentation: deviceKeyData) else {
            throw LicenseIssuerError.invalidRequest
        }

        let signingKey = try loadSigningKey(from: keyURL)
        let encodedDeviceKey = String(requestParts[1])
        let signedMessage = Data("SafarierLicense\nv1\nsh.safarier.app\n\(encodedDeviceKey)".utf8)
        let signature = try signingKey.signature(for: signedMessage)
        return "\(licensePrefix).\(encodedDeviceKey).\(encodeBase64URL(signature))"
    }

    private static func loadSigningKey(from url: URL) throws -> Curve25519.Signing.PrivateKey {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw LicenseIssuerError.missingKey(url)
        }
        let keyText = try String(contentsOf: url, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let seed = Data(base64Encoded: keyText), seed.count == 32,
              let signingKey = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed) else {
            throw LicenseIssuerError.invalidKey
        }
        guard signingKey.publicKey.rawRepresentation.base64EncodedString() == issuerPublicKey else {
            throw LicenseIssuerError.wrongKey
        }
        return signingKey
    }

    private static func decodeBase64URL(_ value: String) -> Data? {
        var base64 = value
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder > 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }
        return Data(base64Encoded: base64)
    }

    private static func encodeBase64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
