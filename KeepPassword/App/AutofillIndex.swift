import AuthenticationServices
import KeepPasswordCore

@MainActor enum AutofillIndex {
    private static var refreshTask: Task<Void, Never>?
    private static var generation = 0

    static func refresh(with payload: VaultPayload) {
        guard AppVariant.supportsSystemAutofill else { return }
        generation += 1
        let request = generation
        let previous = refreshTask
        refreshTask = Task {
            await previous?.value
            guard request == generation else { return }
            let store = ASCredentialIdentityStore.shared
            let state = await store.state()
            guard state.isEnabled, request == generation else { return }
            let identities = await Task.detached(priority: .utility) { makeIdentities(from: payload) }.value
            guard request == generation else { return }
            try? await store.replaceCredentialIdentities(identities)
        }
    }

    private nonisolated static func makeIdentities(from payload: VaultPayload) -> [any ASCredentialIdentity] {
        let passwords = FillCandidate.candidates(in: payload).flatMap { candidate in
            Array(Set(candidate.hosts.flatMap { [$0, FillCandidate.domain($0)].compactMap { $0 } })).map { host in
                ASPasswordCredentialIdentity(serviceIdentifier: .init(identifier: host, type: .domain),
                                             user: candidate.username, recordIdentifier: candidate.id)
            }
        }
        let codes = FillCandidate.codeCandidates(in: payload).flatMap { candidate in
            candidate.hosts.map { host in
                ASOneTimeCodeCredentialIdentity(serviceIdentifier: .init(identifier: host, type: .domain),
                                                label: candidate.username.isEmpty ? candidate.title : candidate.username,
                                                recordIdentifier: candidate.id)
            }
        }
        let keys = payload.entries.compactMap { item -> ASPasskeyCredentialIdentity? in
            guard item.deletedAt == nil, let key = item.passkey else { return nil }
            return ASPasskeyCredentialIdentity(relyingPartyIdentifier: key.rp, userName: key.username,
                                               credentialID: key.credentialID, userHandle: key.handle,
                                               recordIdentifier: item.id.uuidString)
        }
        return (passwords as [any ASCredentialIdentity]) + codes + keys
    }
}
