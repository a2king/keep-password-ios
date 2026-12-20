import KeepPasswordCore
import SwiftUI

struct ItemRow: View {
    let item: VaultItem
    var showsSpace = false

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 3) {
                Text(item.name)
                if item.passkey != nil { Text("通行密钥").font(.caption).foregroundStyle(.secondary) }
                Text(showsSpace ? "\(item.type.title) · \(item.space)" : item.summary)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        } icon: {
            ItemGlyph(item: item)
        }
    }
}

struct ItemGlyph: View {
    let item: VaultItem

    private var service: (String, Color)? {
        guard item.type == .login else { return nil }
        let value = item.url.trimmingCharacters(in: .whitespacesAndNewlines)
        let host = URLComponents(string: value.contains("://") ? value : "https://" + value)?.host?.lowercased() ?? ""
        let known: [(String, String, Color)] = [
            ("github.com", "GH", .indigo), ("google.com", "G", .blue), ("apple.com", "A", .gray),
            ("icloud.com", "iC", .blue), ("alibabacloud.com", "阿", .orange), ("aliyun.com", "阿", .orange),
            ("cloud.tencent.com", "腾", .cyan), ("baidu.com", "百", .blue), ("wechat.com", "微", .green)
        ]
        if let match = known.first(where: { host == $0.0 || host.hasSuffix("." + $0.0) }) {
            return (match.1, match.2)
        }
        guard let initial = item.name.trimmingCharacters(in: .whitespacesAndNewlines).first else { return nil }
        return (String(initial).uppercased(), .indigo)
    }

    var body: some View {
        Group {
            if item.passkey != nil { Image(systemName: "person.badge.key.fill").foregroundStyle(.tint) }
            else if let service { Text(service.0).font(.caption.weight(.bold)).foregroundStyle(service.1) }
            else { Image(systemName: item.type.symbol).font(.subheadline.weight(.semibold)).foregroundStyle(.tint) }
        }
        .frame(width: 34, height: 34)
        .background((service?.1 ?? .indigo).opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityHidden(true)
    }
}
