import CryptoKit
import Foundation

/// 常用验证器的六位 TOTP（RFC 6238，30 秒，HMAC-SHA1）。不把原密钥放进可编码模型。
public struct AccountTOTP {
    private let key: SymmetricKey

    /// 原表可能保存完整的验证器配置链接。只在本地解析，拒绝不支持的参数，避免给出错误验证码。
    public init?(storedKey: String) {
        let value = storedKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.lowercased().hasPrefix("otpauth:") else {
            self.init(base32: value)
            return
        }
        guard let url = URLComponents(string: value), url.host?.lowercased() == "totp",
              let items = url.queryItems else { return nil }
        var parameters = [String: String]()
        for item in items {
            let name = item.name.lowercased()
            guard let value = item.value, parameters.updateValue(value, forKey: name) == nil else { return nil }
        }
        guard parameters["algorithm", default: "SHA1"].uppercased() == "SHA1",
              parameters["period", default: "30"] == "30", parameters["digits", default: "6"] == "6",
              let secret = parameters["secret"] else { return nil }
        self.init(base32: secret)
    }

    public init?(base32: String) {
        var bytes = Data()
        var buffer: UInt16 = 0
        var bits = 0, padding = 0, symbols = 0
        for character in base32 where !character.isWhitespace {
            guard let ascii = character.asciiValue else { return nil }
            if ascii == 61 { padding += 1; continue }
            guard padding == 0 else { return nil }
            let digit: UInt8
            switch ascii {
            case 65...90: digit = ascii - 65
            case 97...122: digit = ascii - 97
            case 50...55: digit = ascii - 50 + 26
            default: return nil
            }
            symbols += 1
            buffer = (buffer << 5) | UInt16(digit)
            bits += 5
            if bits >= 8 {
                bits -= 8
                bytes.append(UInt8(truncatingIfNeeded: buffer >> bits))
            }
        }
        guard !bytes.isEmpty, bits < 5, buffer & ((1 << bits) - 1) == 0,
              padding == 0 || padding == (8 - symbols % 8) % 8 else { return nil }
        key = SymmetricKey(data: bytes)
    }

    public func value(at date: Date) -> (code: String, remaining: Int) {
        let seconds = Int(date.timeIntervalSince1970)
        var counter = Int64(seconds / 30).bigEndian
        let digest = withUnsafeBytes(of: &counter) { Array(HMAC<Insecure.SHA1>.authenticationCode(for: Data($0), using: key)) }
        let offset = Int(digest[19] & 0x0f)
        let number = digest[offset..<(offset + 4)].reduce(UInt32(0)) { $0 << 8 | UInt32($1) } & 0x7fffffff
        return (String(format: "%06u", number % 1_000_000), 30 - seconds % 30)
    }
}
