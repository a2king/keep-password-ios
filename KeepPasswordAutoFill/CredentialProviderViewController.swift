import AuthenticationServices
import KeepPasswordCore
import SwiftUI
import UIKit

final class CredentialProviderViewController: ASCredentialProviderViewController {
    private var host: UIHostingController<AnyView>?

    override func prepareInterfaceForExtensionConfiguration() {
        let message: String
        do {
            try AppGroupProbe().acknowledge()
            message = "扩展已确认共享容器。"
        } catch {
            message = "已启用 Keep Password。可以在主 App 的设置中验证共享容器。"
        }
        show(ProviderView(services: [], requestedID: nil, configuration: message,
                          authenticate: { _ in }, select: { _ in },
                          close: { [weak self] in self?.extensionContext.completeExtensionConfigurationRequest() }))
    }

    override func provideCredentialWithoutUserInteraction(for credentialRequest: any ASCredentialRequest) {
        extensionContext.cancelRequest(withError: ASExtensionError(.userInteractionRequired))
    }

    override func prepareInterfaceToProvideCredential(for credentialRequest: any ASCredentialRequest) {
        if let request = credentialRequest as? ASPasskeyCredentialRequest,
           let key = request.credentialIdentity as? ASPasskeyCredentialIdentity {
            guard !key.credentialID.isEmpty else { cancelPasskey(); return }
            showPasskeys(rp: key.relyingPartyIdentifier, hash: request.clientDataHash, allowed: [key.credentialID])
            return
        }
        let identity = credentialRequest.credentialIdentity
        showList(services: [identity.serviceIdentifier.identifier], requestedID: identity.recordIdentifier,
                 forCodes: credentialRequest is ASOneTimeCodeCredentialRequest)
    }

    override func prepareCredentialList(for serviceIdentifiers: [ASCredentialServiceIdentifier]) {
        try? AppGroupProbe().acknowledge()
        showList(services: serviceIdentifiers.map(\.identifier), requestedID: nil)
    }

    override func prepareOneTimeCodeCredentialList(for serviceIdentifiers: [ASCredentialServiceIdentifier]) {
        showList(services: serviceIdentifiers.map(\.identifier), requestedID: nil, forCodes: true)
    }

    override func prepareInterface(forPasskeyRegistration registrationRequest: any ASCredentialRequest) {
        guard let request = registrationRequest as? ASPasskeyCredentialRequest,
              let identity = request.credentialIdentity as? ASPasskeyCredentialIdentity,
              request.supportedAlgorithms.contains(where: { $0.rawValue == -7 }) else {
            cancelPasskey()
            return
        }
        showPasskeys(rp: identity.relyingPartyIdentifier, hash: request.clientDataHash, allowed: [],
                     registration: identity, excluded: request.excludedCredentials?.map(\.credentialID) ?? [])
    }

    override func prepareCredentialList(for serviceIdentifiers: [ASCredentialServiceIdentifier],
                                        requestParameters: ASPasskeyCredentialRequestParameters) {
        showPasskeys(rp: requestParameters.relyingPartyIdentifier, hash: requestParameters.clientDataHash,
                     allowed: requestParameters.allowedCredentials, services: serviceIdentifiers.map(\.identifier))
    }

    private func cancelPasskey() {
        extensionContext.cancelRequest(withError: ASExtensionError(.userCanceled))
    }

    private func showPasskeys(rp: String, hash: Data, allowed: [Data], registration: ASPasskeyCredentialIdentity? = nil,
                              excluded: [Data] = [], services: [String] = []) {
        guard hash.count == 32 else { cancelPasskey(); return }
        show(PasskeyPicker(rp: rp, allowed: allowed, excluded: excluded, registration: registration,
            finish: { [weak self] key, session in
                guard let self else { return }
                if registration != nil {
                    let object = try key.attestation()
                    try PasskeyInbox.enqueue(key.item(), key: session.key)
                    extensionContext.completeRegistrationRequest(using: ASPasskeyRegistrationCredential(
                        relyingParty: rp, clientDataHash: hash, credentialID: key.credentialID,
                        attestationObject: object), completionHandler: nil)
                } else {
                    let result = try key.assertion(rp: rp, allowed: allowed, hash: hash)
                    extensionContext.completeAssertionRequest(using: ASPasskeyAssertionCredential(
                        userHandle: key.handle, relyingParty: rp, signature: result.signature, clientDataHash: hash,
                        authenticatorData: result.auth, credentialID: key.credentialID), completionHandler: nil)
                }
            }, passwords: services.isEmpty ? nil : { [weak self] in self?.showList(services: services, requestedID: nil) },
            cancel: { [weak self] in self?.cancelPasskey() }))
    }

    private func showList(services: [String], requestedID: String?, forCodes: Bool = false) {
        show(ProviderView(
            services: services, requestedID: requestedID, configuration: nil,
            forCodes: forCodes,
            authenticate: { [weak self] candidate in self?.fill(candidate) },
            select: { [weak self] candidate in self?.fill(candidate) },
            close: { [weak self] in self?.extensionContext.cancelRequest(withError: ASExtensionError(.userCanceled)) }
        ))
    }

    private func fill(_ candidate: FillCandidate) {
        if let otp = candidate.oneTimeCode {
            extensionContext.completeOneTimeCodeRequest(using: ASOneTimeCodeCredential(code: otp.value().code),
                                                        completionHandler: nil)
            return
        }
        extensionContext.completeRequest(withSelectedCredential: ASPasswordCredential(
            user: candidate.username, password: candidate.password
        ), completionHandler: nil)
    }

    private func show(_ viewContent: some View) {
        let content = AnyView(viewContent)
        if let host { host.rootView = content; return }
        let host = UIHostingController(rootView: content)
        self.host = host
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])
        host.didMove(toParent: self)
    }
}

private struct ProviderView: View {
    let services: [String]
    let requestedID: String?
    let configuration: String?
    var forCodes = false
    let authenticate: (FillCandidate) -> Void
    let select: (FillCandidate) -> Void
    let close: () -> Void
    @Environment(\.scenePhase) private var phase
    @Environment(\.isSceneCaptured) private var captured
    @State private var payload: VaultPayload?
    @State private var error: String?
    @State private var busy = false
    @State private var query = ""
    @State private var selection: FillCandidate?

    private var candidates: [FillCandidate] {
        guard let payload else { return [] }
        let all = candidateList(in: payload)
        let hosts = Set(services.compactMap(FillCandidate.host))
        let matching = all.filter { candidate in services.contains(where: candidate.matches) }
            .sorted { !hosts.isDisjoint(with: $0.hosts) && hosts.isDisjoint(with: $1.hosts) }
        let searchable = forCodes && !services.isEmpty ? matching : all
        if !query.isEmpty {
            return searchable.filter { $0.username.localizedStandardContains(query) || $0.title.localizedStandardContains(query) || $0.hosts.contains { $0.localizedStandardContains(query) } }
        }
        return matching.isEmpty ? searchable : matching
    }

    var body: some View {
        NavigationStack {
            Group {
                if let configuration {
                    ContentUnavailableView("自动填充设置", systemImage: "lock.shield", description: Text(configuration))
                } else if payload != nil {
                    List(candidates) { candidate in
                        Button {
                            if let service = services.first, !candidate.hosts.contains(FillCandidate.host(service) ?? "") {
                                selection = candidate
                            } else { select(candidate) }
                        } label: {
                            VStack(alignment: .leading) {
                                Text(candidate.title)
                                if let host = candidate.hosts.first { Text(host).font(.caption) }
                                Text(candidate.username).font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .searchable(text: $query, prompt: forCodes ? "搜索验证码" : "搜索登录账号")
                    .safeAreaInset(edge: .bottom) {
                        if let error { Text(error).font(.footnote).padding().background(.regularMaterial) }
                    }
                    .overlay { if candidates.isEmpty { ContentUnavailableView.search } }
                } else {
                    Form {
                        Button("使用 Face ID、Touch ID 或设备密码", systemImage: "faceid") {
                            Task { await open() }
                        }
                        if busy { ProgressView() }
                        if let error { Text(error).foregroundStyle(.secondary) }
                    }
                    .disabled(busy)
                }
            }
            .toolbar { ToolbarItem(placement: .cancellationAction) {
                Button(configuration == nil ? "取消" : "完成", action: close)
            } }
            .navigationTitle("Keep Password")
            .navigationBarTitleDisplayMode(.inline)
            .confirmationDialog("目标网站：\(services.first ?? "未知") · " + (forCodes ? "填充选择的验证码？" : "填充选择的账号？"), isPresented: Binding(
                get: { selection != nil }, set: { if !$0 { selection = nil } }
            ), titleVisibility: .visible) {
                if let selection {
                    Button("仅此次") { select(selection) }
                    if !forCodes { Button("记住此网站并填充") {
                        guard let service = services.first, payload != nil else { return }
                        do {
                            try FillAssociationQueue.add(candidate: selection, service: service)
                            select(selection)
                        } catch { self.error = error.localizedDescription }
                    } }
                }
            }
        }
        .overlay {
            if captured || phase == .background {
                Rectangle().fill(Color(uiColor: .systemBackground)).ignoresSafeArea()
            }
        }
        .onChange(of: phase) { _, status in if status == .background { payload = nil; selection = nil } }
    }

    private func open() async {
        busy = true
        defer { busy = false }
        do {
            let loaded = try await Task.detached(priority: .userInitiated) {
                let key = try VaultKeychain.deviceKey()
                let disk = try VaultDisk()
                if let catalog = try? disk.loadCatalog() { return catalog }
                let session = try disk.unlock(key: key)
                try disk.storeCatalog(session.payload, keyID: session.key.id)
                return session.payload
            }.value
            if phase != .background && !captured {
                if let requestedID, let candidate = candidateList(in: loaded)
                    .first(where: { $0.id == requestedID && !Set(services.compactMap(FillCandidate.host)).isDisjoint(with: $0.hosts) }) {
                    authenticate(candidate)
                } else {
                    payload = loaded
                }
            }
        } catch {
            self.error = "无法通过设备认证解锁。请先在主 App 的设置中启用设备解锁。"
        }
    }

    private func candidateList(in payload: VaultPayload) -> [FillCandidate] {
        forCodes ? FillCandidate.codeCandidates(in: payload) : FillCandidate.candidates(in: payload)
    }
}

private struct PasskeyPicker: View {
    let rp: String
    let allowed: [Data]
    let excluded: [Data]
    let registration: ASPasskeyCredentialIdentity?
    let finish: (StoredPasskey, OpenVault) throws -> Void
    let passwords: (() -> Void)?
    let cancel: () -> Void
    @Environment(\.scenePhase) private var phase
    @Environment(\.isSceneCaptured) private var captured
    @State private var vault: OpenVault?
    @State private var busy = false
    @State private var message = ""
    @State private var generation = 0

    var body: some View {
        NavigationStack {
            Form {
                Section("网站") { Text(rp) }
                if let vault {
                    let keys = vault.payload.entries.filter { $0.deletedAt == nil }.compactMap(\.passkey)
                        .filter { $0.accepts(rp: rp, allowed: allowed) }
                    if let registration {
                        if keys.contains(where: { excluded.contains($0.credentialID) }) {
                            Text("已有此网站排除的通行密钥，请返回网站登录。")
                        } else {
                            Text(registration.userName)
                            Text("创建后请打开主 App 解锁主库，完成合并与备份。").font(.footnote)
                            Button("创建通行密钥") {
                                perform { try StoredPasskey(rp: rp, username: registration.userName, handle: registration.userHandle) }
                            }
                        }
                    } else {
                        if keys.isEmpty { Text("没有匹配的通行密钥。") }
                        ForEach(keys, id: \.credentialID) { key in
                            Button("使用 \(key.username) 登录") { perform { key } }
                        }
                    }
                } else {
                    Button("验证身份并继续") { Task { await unlock() } }
                    if busy { ProgressView() }
                }
                if let passwords { Button("改用密码", action: passwords) }
                if !message.isEmpty { Text(message) }
            }
            .disabled(busy || captured || phase == .background)
            .navigationTitle("通行密钥")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消", action: cancel) } }
        }
        .overlay { if captured || phase == .background { Color(uiColor: .systemBackground).ignoresSafeArea() } }
        .onChange(of: phase) { _, next in if next == .background { generation += 1; vault = nil } }
        .onChange(of: captured) { _, next in if next { generation += 1; vault = nil } }
    }

    private func perform(_ key: () throws -> StoredPasskey) {
        guard !busy, let vault, phase != .background, !captured else { return }
        busy = true
        do { try finish(key(), vault) }
        catch { busy = false; message = error.localizedDescription }
    }

    private func unlock() async {
        guard !busy else { return }
        let token = generation
        busy = true
        defer { busy = false }
        do {
            let session = try await Task.detached {
                var opened = try VaultDisk().unlock(key: VaultKeychain.deviceKey())
                let ids = Set(opened.payload.entries.map(\.id))
                opened.payload.entries += try PasskeyInbox.pending(key: opened.key).map(\.1).filter { !ids.contains($0.id) }
                return opened
            }.value
            if token == generation, !captured, phase != .background { vault = session; message = "" }
        } catch { message = "请先在主库启用设备解锁，并完成身份验证。" }
    }
}
