import KeepPasswordCore
import SwiftUI

struct ItemRow: View {
    let item: VaultItem
    var showsSpace = false

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 3) {
                Text(item.name)
                Text(showsSpace ? "\(item.type.title) · \(item.space)" : item.summary)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        } icon: {
            Image(systemName: item.type.symbol)
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
        }
    }
}
