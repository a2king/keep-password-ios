import AuthenticationServices
import KeepPasswordCore
import SwiftUI
import UIKit

final class CredentialProviderViewController: ASCredentialProviderViewController {
    private var host: UIHostingController<ProviderView>?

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
        let identity = credentialRequest.credentialIdentity
        showList(services: [identity.serviceIdentifier.identifier], requestedID: identity.recordIdentifier)
    }

    override func prepareCredentialList(for serviceIdentifiers: [ASCredentialServiceIdentifier]) {
        try? AppGroupProbe().acknowledge()
        showList(services: serviceIdentifiers.map(\.identifier), requestedID: nil)
    }

    private func showList(services: [String], requestedID: String?) {
        show(ProviderView(
            services: services, requestedID: requestedID, configuration: nil,
            authenticate: { [weak self] candidate in self?.fill(candidate) },
            select: { [weak self] candidate in self?.fill(candidate) },
            close: { [weak self] in self?.extensionContext.cancelRequest(withError: ASExtensionError(.userCanceled)) }
        ))
    }

    private func fill(_ candidate: FillCandidate) {
        extensionContext.completeRequest(withSelectedCredential: ASPasswordCredential(
            user: candidate.username, password: candidate.password
        ), completionHandler: nil)
    }

    private func show(_ content: ProviderView) {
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
    let authenticate: (FillCandidate) -> Void
    let select: (FillCandidate) -> Void
    let close: () -> Void
    @Environment(\.scenePhase) private var phase
    @Environment(\.isSceneCaptured) private var captured
    @State private var vault: OpenVault?
    @State private var error: String?
    @State private var busy = false
    @State private var query = ""
    @State private var selection: FillCandidate?

    private var candidates: [FillCandidate] {
        guard let vault else { return [] }
        let all = FillCandidate.candidates(in: vault.payload)
        let matching = all.filter { candidate in services.contains(where: candidate.matches) }
        if !query.isEmpty {
            return all.filter { $0.username.localizedStandardContains(query) || $0.title.localizedStandardContains(query) }
        }
        return matching.isEmpty ? all : matching
    }

    var body: some View {
        NavigationStack {
            Group {
                if let configuration {
                    ContentUnavailableView("自动填充设置", systemImage: "lock.shield", description: Text(configuration))
                } else if vault != nil {
                    List(candidates) { candidate in
                        Button {
                            if let service = services.first, !candidate.matches(service: service) {
                                selection = candidate
                            } else { select(candidate) }
                        } label: {
                            VStack(alignment: .leading) {
                                Text(candidate.title)
                                Text(candidate.username).font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .searchable(text: $query, prompt: "搜索登录账号")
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
            .confirmationDialog("填充选择的账号？", isPresented: Binding(
                get: { selection != nil }, set: { if !$0 { selection = nil } }
            ), titleVisibility: .visible) {
                if let selection {
                    Button("仅此次") { select(selection) }
                    Button("记住此网站并填充") {
                        guard let service = services.first, vault != nil else { return }
                        do {
                            try FillAssociationQueue.add(candidate: selection, service: service)
                            select(selection)
                        } catch { self.error = error.localizedDescription }
                    }
                }
            }
        }
        .overlay {
            if captured || phase == .background {
                Rectangle().fill(Color(uiColor: .systemBackground)).ignoresSafeArea()
            }
        }
        .onChange(of: phase) { _, status in if status == .background { vault = nil; selection = nil } }
    }

    private func open() async {
        busy = true
        defer { busy = false }
        do {
            let session = try await Task.detached(priority: .userInitiated) {
                try VaultDisk().unlock(key: VaultKeychain.deviceKey())
            }.value
            if phase != .background && !captured {
                if let requestedID, let candidate = FillCandidate.candidates(in: session.payload)
                    .first(where: { $0.id == requestedID && services.contains(where: $0.matches) }) {
                    authenticate(candidate)
                } else {
                    vault = session
                }
            }
        } catch {
            self.error = "无法通过设备认证解锁。请先在主 App 的设置中启用设备解锁。"
        }
    }
}
