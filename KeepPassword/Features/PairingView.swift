import CoreImage
import CoreImage.CIFilterBuiltins
import KeepPasswordCore
import SwiftUI

struct PairingView: View {
    let vault: VaultState
    let binding: SyncBinding
    var onRecoveredKey: ((VaultKey, String) async throws -> Void)?
    @Environment(\.scenePhase) private var phase
    @Environment(\.isSceneCaptured) private var captured
    @State private var pending: [PairingInfo] = []
    @State private var current: PairingInfo?
    @State private var keys: PairingKeys?
    @State private var approverKey: Data?
    @State private var commitment: String?
    @State private var requesting = false
    @State private var code: String?
    @State private var confirmed = false
    @State private var scanning = false
    @State private var scanned: String?
    @State private var scanConfirm = false
    @State private var operation: Task<Void, Never>?
    @State private var recoveryID: String?

    private var api: VaultSync { VaultState.sync }
    private var token: String { binding.deviceToken }

    var body: some View {
        Form {
            if let current, let keys {
                Section("配对请求") {
                    Text(current.status)
                    if let code { Text(code).font(.title.monospacedDigit()) }
                    if requesting, !captured, phase == .active,
                       let content = try? keys.makeQR(pairingID: current.id),
                       let image = qrImage(content) {
                        Image(decorative: image, scale: 1).interpolation(.none).resizable()
                            .scaledToFit().frame(maxHeight: 200)
                            .accessibilityLabel("设备配对二维码")
                    }
                    if let code, !confirmed {
                        Button("确认两台设备的验证码一致") {
                            confirmed = true
                            if !requesting { run { try await approve() } }
                        }
                        .accessibilityHint(code)
                    }
                    Button("取消配对", role: .destructive) { cancel() }
                }
            } else {
                Section("从另一台设备取得保险库密钥") {
                    Button("发起配对") { run { try await start() } }
                }
                if onRecoveredKey == nil {
                    Section("批准新设备") {
                        Button("刷新待批准请求") { run { pending = try await api.pairings(token: token) } }
                        ForEach(pending) { info in
                            Button(info.requesterDeviceName ?? "未命名设备") { run { try await offer(info) } }
                        }
                        Button("扫描配对二维码", systemImage: "qrcode.viewfinder") { scanning = true }
                    }
                }
            }
        }
        .navigationTitle("设备配对")
        .sheet(isPresented: $scanning) {
            QRView { value in
                do {
                    _ = try PairingKeys.parseQR(value)
                    scanned = value
                    scanConfirm = true
                } catch { vault.message = "二维码不是有效的设备配对请求。" }
            }
        }
        .confirmationDialog("允许该新设备取得保险库密钥？", isPresented: $scanConfirm, titleVisibility: .visible) {
            Button("批准") { run { try await approveScan() } }
            Button("取消", role: .cancel) { scanned = nil }
        }
        .sheet(isPresented: Binding(get: { vault.recovery != nil }, set: { if !$0 { vault.cancelRecovery() } })) {
            if let recovery = vault.recovery { RecoveryView(vault: vault, recovery: recovery) }
        }
        .onChange(of: vault.completedRecovery) { _, _ in
            if let id = recoveryID {
                recoveryID = nil
                Task { try? await api.completePairing(id: id, token: token) }
                reset()
            }
        }
        .task(id: current?.id) {
            while current != nil && !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(2))
                    try await poll()
                } catch is CancellationError {
                    return
                } catch {
                    if !Task.isCancelled { vault.message = error.localizedDescription; reset() }
                    return
                }
            }
        }
        .onDisappear {
            operation?.cancel()
            if let id = current?.id, recoveryID == nil {
                Task { _ = try? await api.pairingAction("reject", id: id, token: token) }
            }
        }
    }

    private func run(_ body: @escaping () async throws -> Void) {
        guard operation == nil else { return }
        operation = Task {
            defer { operation = nil }
            do { try await body() }
            catch let error as SyncFailure where error.status == 404 && onRecoveredKey != nil {
                if !Task.isCancelled { vault.message = "当前服务暂未开放 PC 配对，请使用邮件验证码和 .kpkey 恢复。" }
            }
            catch { if !Task.isCancelled { vault.message = error.localizedDescription } }
        }
    }

    private func start() async throws {
        let new = try PairingKeys()
        let info = try await api.createPairing(token: token, commitment: new.commitment)
        requesting = true
        keys = new
        current = info
    }

    private func offer(_ info: PairingInfo) async throws {
        guard let commitment = info.commitment, !info.ended else { throw VaultError.invalidData }
        let new = try PairingKeys()
        let offered = try await api.pairingAction("offer", id: info.id, token: token, value: new.publicKeyText)
        requesting = false
        self.commitment = commitment
        keys = new
        current = offered
    }

    private func poll() async throws {
        guard operation == nil, recoveryID == nil, let current, let keys else { return }
        var info = try await api.pairing(id: current.id, token: token)
        guard !Task.isCancelled else { return }
        if info.ended { reset(); vault.message = "配对请求已结束。"; return }
        if requesting, info.status != "requested" {
            let peer = try PairingKeys.parsePublicKey(info.approverPublicKey)
            if let approverKey, approverKey != peer { throw VaultError.invalidData }
            approverKey = peer
            code = keys.code(requester: Data(base64Encoded: keys.publicKeyText)!, approver: peer)
            if info.status == "offered" {
                info = try await api.pairingAction("reveal", id: info.id, token: token, value: keys.publicKeyText)
            }
            if let envelope = info.envelope, info.status == "approved",
               let key = try keys.open(envelope: envelope, approver: peer, pairingID: info.id, confirmedCode: confirmed) {
                recoveryID = info.id
                if let onRecoveredKey {
                    do { try await onRecoveredKey(key, info.id) }
                    catch { recoveryID = nil; throw error }
                } else {
                    await vault.perform { generation in try await vault.prepareRecovery(key: key, generation: generation) }
                    if vault.recovery == nil { recoveryID = nil }
                }
            }
        } else if !requesting, info.status == "revealed" {
            let peer = try PairingKeys.parsePublicKey(info.requesterPublicKey)
            guard PairingKeys.commitment(peer) == commitment else { throw VaultError.invalidData }
            code = keys.code(requester: peer, approver: Data(base64Encoded: keys.publicKeyText)!)
        }
        self.current = info
    }

    private func approve() async throws {
        guard let current, let keys, let key = vault.opened?.key else { throw VaultError.unavailable }
        let info = try await api.pairing(id: current.id, token: token)
        guard info.status == "revealed" else { throw VaultError.invalidData }
        let peer = try PairingKeys.parsePublicKey(info.requesterPublicKey)
        guard PairingKeys.commitment(peer) == commitment,
              keys.code(requester: peer, approver: Data(base64Encoded: keys.publicKeyText)!) == code else {
            throw VaultError.invalidData
        }
        let envelope = try keys.seal(key: key, requester: peer, pairingID: info.id)
        _ = try await api.pairingAction("approve", id: info.id, token: token, value: envelope)
        reset()
        vault.message = "已批准配对。"
    }

    private func approveScan() async throws {
        guard let scanned, let key = vault.opened?.key else { throw VaultError.unavailable }
        self.scanned = nil
        let qr = try PairingKeys.parseQR(scanned)
        let info = try await api.pairing(id: qr.id, token: token)
        guard info.status == "requested", PairingKeys.commitment(qr.publicKey) == info.commitment else {
            throw VaultError.invalidData
        }
        let keys = try PairingKeys()
        let envelope = try keys.seal(key: key, requester: qr.publicKey, pairingID: qr.id, scanSecret: qr.secret)
        _ = try await api.pairingAction("offer", id: qr.id, token: token, value: keys.publicKeyText)
        _ = try await api.pairingAction("approve", id: qr.id, token: token, value: envelope)
        vault.message = "已批准配对。"
    }

    private func cancel() {
        guard let id = current?.id else { return }
        reset()
        run { _ = try await api.pairingAction("reject", id: id, token: token) }
    }

    private func reset() {
        current = nil; keys = nil; code = nil; approverKey = nil; commitment = nil; confirmed = false
    }

    private func qrImage(_ content: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(content.utf8)
        guard let output = filter.outputImage else { return nil }
        return CIContext().createCGImage(output, from: output.extent)
    }
}
