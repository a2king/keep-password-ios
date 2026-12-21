import CryptoKit
import Foundation

public struct OTP: Sendable {
    enum Algorithm: String {
        case sha1 = "SHA1", sha256 = "SHA256", sha512 = "SHA512"
    }

    public let label: String
    public let issuer: String?
    public let digits: Int
    public let period: Int
    private let algorithm: Algorithm
    private let secret: Data

    public init(_ text: String) throws {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= 4096 else { throw VaultError.invalidData }
        var value = text
        var parsedDigits = 6
        var parsedPeriod = 30
        var parsedAlgorithm = Algorithm.sha1
        var parsedIssuer: String?
        var parsedLabel = ""
        if text.lowercased().hasPrefix("otpauth:") {
            guard let url = URLComponents(string: text), url.host?.lowercased() == "totp",
                  url.user == nil, url.password == nil, url.port == nil else {
                throw VaultError.invalidData
            }
            let query = url.queryItems ?? []
            func parameter(_ name: String) -> String? {
                query.first { $0.name.lowercased() == name }?.value
            }
            guard let key = parameter("secret") else { throw VaultError.invalidData }
            value = key
            let label = String(url.path.drop(while: { $0 == "/" }))
            let parts = label.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            parsedLabel = (parts.last.map(String.init) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            parsedIssuer = parameter("issuer")?.trimmingCharacters(in: .whitespacesAndNewlines).nonempty
                ?? (parts.count == 2 ? String(parts[0]).trimmingCharacters(in: .whitespacesAndNewlines).nonempty : nil)
            if let item = parameter("digits") {
                guard let number = Int(item), (6...8).contains(number) else { throw VaultError.invalidData }
                parsedDigits = number
            }
            if let item = parameter("period") {
                guard let number = Int(item), (1...3600).contains(number) else { throw VaultError.invalidData }
                parsedPeriod = number
            }
            if let item = parameter("algorithm") {
                guard let hash = Algorithm(rawValue: item.uppercased()) else { throw VaultError.invalidData }
                parsedAlgorithm = hash
            }
        }
        secret = try Self.decodeBase32(value)
        label = parsedLabel
        issuer = parsedIssuer
        digits = parsedDigits
        period = parsedPeriod
        algorithm = parsedAlgorithm
    }

    public func value(at date: Date = .now) -> (code: String, remaining: Int) {
        let seconds = UInt64(max(0, date.timeIntervalSince1970))
        let step = UInt64(period)
        let message = withUnsafeBytes(of: (seconds / step).bigEndian) { Data($0) }
        let key = SymmetricKey(data: secret)
        let mac: [UInt8]
        switch algorithm {
        case .sha1: mac = Array(HMAC<Insecure.SHA1>.authenticationCode(for: message, using: key))
        case .sha256: mac = Array(HMAC<SHA256>.authenticationCode(for: message, using: key))
        case .sha512: mac = Array(HMAC<SHA512>.authenticationCode(for: message, using: key))
        }
        let index = Int(mac[mac.count - 1] & 15)
        let number = mac[index..<(index + 4)].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) } & 0x7fffffff
        let modulus = (0..<digits).reduce(UInt32(1)) { result, _ in result * 10 }
        let code = String(number % modulus)
        return (String(repeating: "0", count: digits - code.count) + code, period - Int(seconds % step))
    }

    public func generatesSameCodes(as other: OTP) -> Bool {
        secret == other.secret && digits == other.digits && period == other.period && algorithm == other.algorithm
    }

    private static func decodeBase32(_ text: String) throws -> Data {
        var bits = 0
        var value = 0
        var result = Data()
        var seenPadding = false
        for byte in text.uppercased().utf8 {
            switch byte {
            case 9, 10, 13, 32, 45: continue
            case 61: seenPadding = true
            default:
                guard !seenPadding else { throw VaultError.invalidData }
                let digit: Int
                switch byte {
                case 65...90: digit = Int(byte - 65)
                case 50...55: digit = Int(byte - 50 + 26)
                default: throw VaultError.invalidData
                }
                value = (value << 5) | digit
                bits += 5
                if bits >= 8 {
                    bits -= 8
                    result.append(UInt8(value >> bits))
                    value &= (1 << bits) - 1
                }
            }
        }
        guard !result.isEmpty, value == 0, bits < 5 else { throw VaultError.invalidData }
        return result
    }
}
