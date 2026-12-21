import KeepPasswordCore
import SwiftUI

struct ToolsView: View {
    let vault: VaultState

    var body: some View {
        List {
            NavigationLink { GeneratorView() } label: { Label("密码生成器", systemImage: "key") }
            NavigationLink { AuditView(vault: vault) } label: { Label("安全检查", systemImage: "checkmark.shield") }
        }
        .navigationTitle("工具")
    }
}

private struct GeneratorView: View {
    enum Mode: String, CaseIterable, Identifiable {
        case characters = "随机字符", words = "单词", pin = "PIN"
        var id: Self { self }
    }
    @State private var mode = Mode.characters
    @State private var length = 20
    @State private var wordCount = 10
    @State private var pinLength = 8
    @State private var numbers = true
    @State private var symbols = true
    @State private var value = ""
    @State private var copied = false

    var body: some View {
        Form {
            Picker("模式", selection: $mode) { ForEach(Mode.allCases) { Text($0.rawValue).tag($0) } }
            switch mode {
            case .characters:
                Stepper("长度 \(length)", value: $length, in: 8...64)
                Toggle("包含数字", isOn: $numbers)
                Toggle("包含符号", isOn: $symbols)
            case .words: Stepper("单词数 \(wordCount)", value: $wordCount, in: 4...16)
            case .pin: Stepper("位数 \(pinLength)", value: $pinLength, in: 4...16)
            }
            Section {
                if !value.isEmpty { Text(value).font(.body.monospaced()) }
                Button("重新生成", systemImage: "arrow.clockwise", action: generate)
                Button(copied ? "已复制" : "复制", systemImage: "document.on.document") {
                    copySecret(value)
                    copied = true
                }
                .disabled(value.isEmpty)
            }
        }
        .navigationTitle("密码生成器")
        .onAppear(perform: generate)
        .onChange(of: mode) { generate() }
        .onChange(of: length) { generate() }
        .onChange(of: wordCount) { generate() }
        .onChange(of: pinLength) { generate() }
        .onChange(of: numbers) { generate() }
        .onChange(of: symbols) { generate() }
    }

    private func generate() {
        copied = false
        value = switch mode {
        case .characters: PasswordTools.password(length: length, includesNumbers: numbers, includesSymbols: symbols)
        case .words: PasswordTools.words(count: wordCount)
        case .pin: PasswordTools.pin(length: pinLength)
        }
    }
}

struct AuditView: View {
    let vault: VaultState
    @State private var category: AuditFinding.Category?
    @State private var leaks: [UUID: Int] = [:]
    @State private var started = false
    @State private var confirm = false

    var body: some View {
        List {
            Section("本地检查") {
                let findings = PasswordTools.audit(vault.items)
                if findings.isEmpty { Text("未发现空密码、弱密码或重复密码。").foregroundStyle(.secondary) }
                Picker("风险类型", selection: $category) {
                    Text("全部 \(findings.count)").tag(nil as AuditFinding.Category?)
                    ForEach(AuditFinding.Category.allCases, id: \.self) { kind in
                        Text("\(kind.rawValue) \(findings.filter { $0.category == kind }.count)").tag(Optional(kind))
                    }
                }
                ForEach(findings.filter { category == nil || $0.category == category }) { finding in
                    NavigationLink(value: finding.itemID) {
                        LabeledContent(finding.title, value: finding.category.rawValue)
                    }
                }
            }
            Section("泄露检查") {
                Button("开始联网检查") { confirm = true }.disabled(vault.busy)
                if vault.busy { ProgressView() }
                if started, leaks.isEmpty { Text("未找到已知泄露密码。") }
                ForEach(vault.items.filter { leaks[$0.id] != nil }) { item in
                    NavigationLink(value: item.id) {
                        LabeledContent(item.name, value: "\(leaks[item.id] ?? 0) 次泄露记录")
                    }
                }
            }
        }
        .navigationTitle("安全检查")
        .onChange(of: vault.revision) { leaks = [:]; started = false }
        .confirmationDialog("查询已知泄露？", isPresented: $confirm) {
            Button("开始查询") { Task { await check() } }
        } message: { Text("查询服务只接收密码 SHA-1 哈希的前五位。") }
    }

    private func check() async {
        await vault.perform { _ in
            var checked: [String: Int] = [:]
            var results: [UUID: Int] = [:]
            for item in vault.items {
                for account in item.accounts where !account.password.isEmpty {
                    guard vault.opened != nil else { return }
                    let count: Int
                    if let previous = checked[account.password] { count = previous }
                    else {
                        count = try await PasswordTools.breachCount(account.password)
                        checked[account.password] = count
                    }
                    if count > 0 { results[item.id] = max(count, results[item.id] ?? 0) }
                }
            }
            leaks = results
            started = true
        }
    }
}
