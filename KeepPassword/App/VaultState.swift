import Foundation
import KeepPasswordCore
import Observation

enum AppVariant {
    #if PERSONAL_TEAM_BUILD
    static let supportsSystemAutofill = false
    #else
    static let supportsSystemAutofill = true
    #endif
}

@MainActor @Observable
final class VaultState {
    private(set) var opened: OpenVault?
    private(set) var exists = false
    private(set) var busy = false
    private(set) var deviceUnlockEnabled: Bool?
    private(set) var deviceUnlockIssue: String?
    private(set) var foreground = true
    var space: String?
    var message: String?
    var pendingKeyExport: Data?
    private(set) var binding: SyncBinding?
    private(set) var syncStatusText = ""
    private(set) var recovery: Recovery?
    private(set) var completedRecovery = 0
    private(set) var objectStatus = ""
    private var objectTask: Task<Void, Never>?
    private var pendingBackup: OpenVault?
    private var authenticatingDevice = false
    private var deviceKeyNeedsRepair = false
    private(set) var importedIDs: Set<UUID> = Set(
        (UserDefaults.standard.stringArray(forKey: "latestCSVImport") ?? []).compactMap(UUID.init(uuidString:))
    )
    private static let objectConfigAccount = "object-backup-config"
    private var recent: [UUID] = (UserDefaults.standard.stringArray(forKey: "recentVaultItems") ?? [])
        .compactMap(UUID.init(uuidString:))
    private var automaticSyncTask: Task<Void, Never>?
    private var restoreRequiresManualSync = UserDefaults.standard.bool(forKey: "restoreRequiresManualSync")
    private var lockGeneration = 0
    private let disk = try? (AppVariant.supportsSystemAutofill ? VaultDisk() : VaultDisk.appPrivate())
    static let sync: VaultSync = {
        let value = Bundle.main.object(forInfoDictionaryKey: "VaultSyncBaseURL") as? String
        let configured = value.flatMap(URL.init(string:))
        let baseURL = configured.flatMap { $0.scheme == "https" && $0.host != nil ? $0 : nil }
        return VaultSync(baseURL: baseURL ?? VaultSync.productionURL)
    }()
    private static let bindingAccount = "sync-binding"

    init() { refresh() }

    var items: [VaultItem] { opened?.payload.entries.filter { $0.deletedAt == nil } ?? [] }
    var spaces: [String] {
        Array(Set((opened?.payload.spaces ?? []) + items.map(\.space))).sorted()
    }
    var currentItems: [VaultItem] { items.filter { space == nil || $0.space == space } }
    var recentItems: [VaultItem] { recent.compactMap { id in currentItems.first { $0.id == id } } }
    var keyID: String? { opened?.key.id }

    struct Recovery: Sendable {
        let key: VaultKey
        let cloud: VaultPayload
        let conflicts: [VaultConflict]
        let cloudVersion: Int64
        let keyVersion: Int64
    }

    func refresh() {
        exists = disk?.exists ?? false
        do {
            let data = try VaultKeychain.read(account: Self.bindingAccount)
            binding = try data.map { try JSONDecoder().decode(SyncBinding.self, from: $0) }
        } catch { /* Keep the in-memory binding while the device is locked. */ }
    }

    func visit(_ id: UUID) {
        recent.removeAll { $0 == id }
        recent.insert(id, at: 0)
        if recent.count > 30 { recent.removeLast() }
        UserDefaults.standard.set(recent.map(\.uuidString), forKey: "recentVaultItems")
    }

    func setForeground(_ value: Bool) {
        foreground = value
        if !value {
            if authenticatingDevice { lockGeneration += 1 }
            pendingBackup = nil
            objectTask?.cancel()
        }
    }

    func lock() {
        lockGeneration += 1
        opened = nil
        pendingKeyExport = nil
        recovery = nil
        message = nil
        deviceUnlockIssue = nil
        pendingBackup = nil
        automaticSyncTask?.cancel()
        automaticSyncTask = nil
    }

    func unlock(shortKey: String) async {
        guard let disk else { message = VaultError.unavailable.localizedDescription; return }
        await perform { generation in
            let result = try await Task.detached(priority: .userInitiated) { try disk.unlock(shortKey: shortKey) }.value
            guard generation == lockGeneration else { return }
            opened = result
            AutofillIndex.refresh(with: result.payload)
            if deviceKeyNeedsRepair { await repairDeviceKey(result.key) }
        }
        didUnlock()
    }

    func initialize(shortKey: String, restored: OpenVault? = nil, cloud: SyncBinding? = nil,
                    pairingID: String? = nil) async {
        guard let disk else { message = VaultError.unavailable.localizedDescription; return }
        await perform { generation in
            guard !disk.exists else { throw VaultError.alreadyExists }
            try Task.checkCancellation()
            if let cloud {
                try VaultKeychain.write(JSONEncoder().encode(cloud), account: Self.bindingAccount)
            } else if binding != nil {
                try VaultKeychain.delete(account: Self.bindingAccount)
                binding = nil
                syncStatusText = ""
            }
            let result: OpenVault
            do {
                result = try await Task.detached(priority: .userInitiated) {
                    try disk.create(shortKey: shortKey, key: restored?.key, payload: restored?.payload ?? .init())
                }.value
            } catch {
                if cloud != nil { try? VaultKeychain.delete(account: Self.bindingAccount) }
                throw error
            }
            if let cloud {
                binding = cloud
                syncStatusText = "已从 Keep Password 云存储恢复。"
                if let pairingID {
                    Task { try? await Self.sync.completePairing(id: pairingID, token: cloud.deviceToken) }
                }
            }
            // Do not start sync on the first open of a restored snapshot.
            // Subsequent edits or a manual sync use the newly persisted binding.
            if generation == lockGeneration {
                opened = result
                AutofillIndex.refresh(with: result.payload)
                if restored == nil { pendingKeyExport = try result.key.export() }
            }
            exists = disk.exists
        }
    }

    func resetShortKey(file: Data, newShortKey: String) async {
        guard let disk else { return }
        await perform { generation in
            let restored = try await Task.detached {
                let vault = try disk.unlock(key: VaultKey(file: file))
                try disk.replace(vault, shortKey: newShortKey)
                return vault
            }.value
            guard generation == lockGeneration else { return }
            opened = restored
            AutofillIndex.refresh(with: restored.payload)
            if deviceKeyNeedsRepair { await repairDeviceKey(restored.key) }
        }
        didUnlock()
    }

    func deviceUnlock() async {
        guard let disk, foreground, opened == nil else { return }
        await perform { generation in
            let shared = AppVariant.supportsSystemAutofill
            deviceUnlockIssue = nil
            authenticatingDevice = true
            defer { authenticatingDevice = false }
            do {
                let key = try await Task.detached(priority: .userInitiated) {
                    try VaultKeychain.biometricDeviceKey(shared: shared)
                }.value
                guard lockGeneration == generation else { return }
                do {
                    let result = try await Task.detached(priority: .userInitiated) { try disk.unlock(key: key) }.value
                    guard lockGeneration == generation else { return }
                    opened = result
                    deviceKeyNeedsRepair = false
                    AutofillIndex.refresh(with: result.payload)
                } catch VaultError.wrongKey {
                    guard lockGeneration == generation else { return }
                    deviceKeyNeedsRepair = true
                    deviceUnlockIssue = "Face ID 已通过。请用短密钥验证一次，系统会自动更新保险库的 Face ID 密钥。"
                } catch {
                    guard lockGeneration == generation else { return }
                    deviceUnlockIssue = "Face ID 已通过，但暂时无法读取保险库：\(error.localizedDescription)"
                }
            } catch DeviceUnlockError.notEnabled, DeviceUnlockError.cancelled, DeviceUnlockError.authenticationFailed {
                // The short key is available when device authentication is skipped or does not succeed.
            } catch {
                guard lockGeneration == generation else { return }
                deviceUnlockIssue = error.localizedDescription
            }
        }
        didUnlock()
    }

    func changeShortKey(current: String, new: String) async -> Bool {
        guard let disk, opened != nil, VaultDisk.validNumericShortKey(new) else { return false }
        var changed = false
        await perform { _ in
            try await Task.detached(priority: .userInitiated) { try disk.changeShortKey(current: current, new: new) }.value
            changed = true
        }
        return changed
    }

    private func repairDeviceKey(_ key: VaultKey) async {
        deviceKeyNeedsRepair = true
        let shared = AppVariant.supportsSystemAutofill
        do {
            try await Task.detached(priority: .userInitiated) {
                try VaultKeychain.delete(account: VaultKeychain.biometricAccount, shared: shared)
                try VaultKeychain.enableDeviceKey(key, shared: shared)
            }.value
            deviceKeyNeedsRepair = false
            deviceUnlockEnabled = true
            deviceUnlockIssue = nil
        } catch {
            deviceUnlockEnabled = try? VaultKeychain.isDeviceUnlockEnabled(shared: shared)
            if opened != nil { message = "Face ID 密钥更新失败：\(error.localizedDescription)" }
        }
    }

    func refreshDeviceUnlockStatus() {
        do {
            deviceUnlockEnabled = try VaultKeychain.isDeviceUnlockEnabled(shared: AppVariant.supportsSystemAutofill)
        } catch {
            deviceUnlockEnabled = nil
            message = error.localizedDescription
        }
    }

    func setDeviceUnlockEnabled(_ enabled: Bool) async {
        guard let key = opened?.key, deviceUnlockEnabled != enabled else { return }
        await perform { generation in
            try await Task.detached {
                if enabled {
                    try VaultKeychain.enableDeviceKey(key, shared: AppVariant.supportsSystemAutofill)
                } else {
                    try VaultKeychain.delete(account: VaultKeychain.biometricAccount, shared: AppVariant.supportsSystemAutofill)
                }
            }.value
            deviceKeyNeedsRepair = false
            if lockGeneration == generation { deviceUnlockEnabled = enabled }
        }
    }

    func exportKey(shortKey: String) async throws -> Data {
        guard let disk else { throw VaultError.unavailable }
        return try await Task.detached { try disk.unlock(shortKey: shortKey).key.export() }.value
    }

    func save(_ item: VaultItem) throws {
        try change { payload in
            var item = item
            item.updatedAt = VaultPayload.timestamp()
            if let index = payload.entries.firstIndex(where: { $0.id == item.id }) {
                payload.entries[index] = item
            } else {
                payload.entries.append(item)
            }
            if !item.space.isEmpty, !payload.spaces.contains(item.space) { payload.spaces.append(item.space) }
            for tag in item.tags where !payload.tags.contains(tag) { payload.tags.append(tag) }
        }
    }

    func remove(_ ids: Set<UUID>) throws {
        try change { payload in
            let time = VaultPayload.timestamp()
            for index in payload.entries.indices where ids.contains(payload.entries[index].id) {
                payload.entries[index].remove(at: time)
            }
        }
    }

    func importCSV(_ items: [VaultItem]) throws {
        try change { $0.entries.append(contentsOf: items) }
        importedIDs = Set(items.map(\.id))
        UserDefaults.standard.set(importedIDs.map(\.uuidString), forKey: "latestCSVImport")
    }

    func undoCSVImport() throws {
        try remove(importedIDs)
        importedIDs = []
        UserDefaults.standard.removeObject(forKey: "latestCSVImport")
    }

    func change(_ mutation: (inout VaultPayload) -> Void) throws {
        guard !busy, let disk, var vault = opened else { throw VaultError.unavailable }
        mutation(&vault.payload)
        try disk.save(vault)
        opened = vault
        AutofillIndex.refresh(with: vault.payload)
        scheduleObjectBackup(vault)
        scheduleSync()
    }

    func didUnlock() {
        guard opened != nil, !busy else { return }
        if AppVariant.supportsSystemAutofill, let pending = try? FillAssociationQueue.pending(), !pending.isEmpty {
            do {
                try change { payload in
                    for (_, association) in pending {
                        guard let index = payload.entries.firstIndex(where: {
                            $0.id == association.itemID && $0.deletedAt == nil &&
                                $0.accounts.contains(where: { $0.id == association.accountID })
                        }) else { continue }
                        let field = "autofillDomain.\(association.accountID.uuidString)." + association.host
                        payload.entries[index].fields[field] = association.host
                        payload.entries[index].updatedAt = VaultPayload.timestamp()
                    }
                }
                FillAssociationQueue.confirm(pending.map(\.0))
            } catch { message = error.localizedDescription }
        }
        scheduleSync()
    }

    private func scheduleSync() {
        guard binding != nil, opened != nil, !restoreRequiresManualSync else { return }
        automaticSyncTask?.cancel()
        automaticSyncTask = Task {
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            automaticSyncTask = nil
            guard !Task.isCancelled, opened != nil, !busy, recovery == nil else { return }
            await perform { generation in
                do { try await sync(generation: generation) }
                catch { /* Sync status is visible in Settings. */ }
            }
        }
    }

    func toggleFavorite(_ id: UUID) {
        guard var item = items.first(where: { $0.id == id }) else { return }
        item.favorite.toggle()
        do { try save(item) } catch { message = error.localizedDescription }
    }

    func requestCode(email: String) async {
        await perform { _ in
            try await Self.sync.requestCode(email: email)
            syncStatusText = "已提交邮件验证码请求。"
        }
    }

    func bind(email: String, password: String, code: String, name: String) async {
        await perform { generation in
            let bound = try await Self.sync.bind(email: email, password: password, code: code, name: name)
            try VaultKeychain.write(JSONEncoder().encode(bound), account: Self.bindingAccount)
            binding = bound
            guard generation == lockGeneration else { return }
            try await sync(generation: generation)
        }
    }

    func syncNow() async {
        await perform { generation in try await sync(generation: generation) }
    }

    func unbind() async {
        guard let binding else { return }
        await perform { _ in
            try await Self.sync.unbind(token: binding.deviceToken)
            try VaultKeychain.delete(account: Self.bindingAccount)
            self.binding = nil
            setRestoreSyncPause(false)
            syncStatusText = ""
        }
    }

    func prepareRecovery(file: Data) async {
        await perform { generation in
            try await prepareRecovery(key: VaultKey(file: file), generation: generation)
        }
    }

    func prepareRecovery(key: VaultKey, generation: Int) async throws {
        guard let binding, let local = opened else { throw VaultError.unavailable }
        let status = try await Self.sync.status(token: binding.deviceToken)
        guard let cloud = try await Self.sync.fetch(token: binding.deviceToken, status: status, key: key),
              generation == lockGeneration else { return }
        recovery = Recovery(key: key, cloud: cloud, conflicts: VaultMerge.conflicts(local: local.payload, remote: cloud),
                            cloudVersion: status.vaultVersion, keyVersion: status.keyVersion)
    }

    func recover(shortKey: String, choices: [UUID: Bool]) async {
        guard let recovery, let binding, let disk else { return }
        await perform { generation in
            let local = try await Task.detached { try disk.unlock(shortKey: shortKey) }.value
            let cloud = try await Self.sync.status(token: binding.deviceToken)
            guard generation == lockGeneration,
                  cloud.vaultVersion == recovery.cloudVersion, cloud.keyVersion == recovery.keyVersion else {
                throw SyncFailure.retryRecovery
            }
            let merged = VaultMerge.combine(local: local.payload, remote: recovery.cloud, choices: choices,
                                            recordResolution: true)
            let vault = OpenVault(key: recovery.key, payload: merged)
            let refreshDeviceKey = vault.key.id != local.key.id && shouldKeepDeviceUnlock()
            try await Task.detached { try disk.replace(vault, shortKey: shortKey) }.value
            if refreshDeviceKey { await repairDeviceKey(vault.key) }
            guard generation == lockGeneration else { return }
            opened = vault
            self.recovery = nil
            completedRecovery += 1
            AutofillIndex.refresh(with: merged)
            try await sync(generation: generation)
        }
    }

    func restore(file: Data, keyFile: Data?, shortKey: String, restoredKey: VaultKey? = nil) async {
        guard let disk else { return }
        await perform { generation in
            let verified = try await Task.detached { try disk.unlock(shortKey: shortKey) }.value
            let key = try restoredKey ?? keyFile.map { try VaultKey(file: $0) } ?? verified.key
            let payload = try VaultArchive(file: file).open(key: key)
            guard generation == lockGeneration else { return }
            let restored = OpenVault(key: key, payload: payload)
            let refreshDeviceKey = key.id != verified.key.id && shouldKeepDeviceUnlock()
            try await Task.detached { try disk.replace(restored, shortKey: shortKey) }.value
            if refreshDeviceKey { await repairDeviceKey(key) }
            guard generation == lockGeneration else { return }
            opened = restored
            if binding != nil {
                setRestoreSyncPause(true)
                syncStatusText = "已恢复本机备份。请在确认内容后手动同步。"
            }
            AutofillIndex.refresh(with: restored.payload)
        }
    }

    private func shouldKeepDeviceUnlock() -> Bool {
        if deviceKeyNeedsRepair { return true }
        return (try? VaultKeychain.isDeviceUnlockEnabled(shared: AppVariant.supportsSystemAutofill)) ?? false
    }

    func saveObjectConfig(_ configuration: ObjectBackupConfiguration) throws {
        try configuration.validate()
        try VaultKeychain.write(JSONEncoder().encode(configuration), account: Self.objectConfigAccount)
    }

    func objectConfig() -> ObjectBackupConfiguration? {
        guard let data = try? VaultKeychain.read(account: Self.objectConfigAccount) else { return nil }
        return try? JSONDecoder().decode(ObjectBackupConfiguration.self, from: data)
    }

    private func scheduleObjectBackup(_ session: OpenVault) {
        guard foreground, objectConfig()?.automatic == true else { return }
        pendingBackup = session
        guard objectTask == nil else { return }
        objectTask = Task {
            defer { objectTask = nil }
            while let snapshot = pendingBackup, let configuration = objectConfig(),
                  configuration.automatic, foreground, opened != nil, !Task.isCancelled {
                pendingBackup = nil
                do {
                    try await ObjectBackup(configuration: configuration).upload(snapshot)
                    if opened != nil { objectStatus = "已自动备份。" }
                } catch {
                    if opened != nil && !Task.isCancelled { objectStatus = "自动备份失败，可在对象存储页面重试。" }
                }
            }
        }
    }

    func cancelRecovery() { recovery = nil }

    private func sync(generation: Int) async throws {
        guard let disk, let opened, let binding else { return }
        do {
            let result = try await Self.sync.synchronize(opened, token: binding.deviceToken)
            if result.payload != opened.payload { try disk.save(result) }
            guard generation == lockGeneration else { return }
            self.opened = result
            if result.payload != opened.payload { scheduleObjectBackup(result) }
            setRestoreSyncPause(false)
            AutofillIndex.refresh(with: result.payload)
            syncStatusText = "已同步 · \(Date.now.formatted(date: .omitted, time: .shortened))"
        } catch {
            syncStatusText = "同步暂停 · \(error.localizedDescription)"
            throw error
        }
    }

    private func setRestoreSyncPause(_ value: Bool) {
        restoreRequiresManualSync = value
        UserDefaults.standard.set(value, forKey: "restoreRequiresManualSync")
    }

    func perform(_ operation: (Int) async throws -> Void) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do { try await operation(lockGeneration) }
        catch DeviceUnlockError.cancelled { }
        catch { message = error.localizedDescription }
    }
}

private extension SyncFailure {
    static var retryRecovery: any Error { RecoveryChanged() }
    struct RecoveryChanged: LocalizedError {
        var errorDescription: String? { "云端版本已变化，请重新载入冲突。"}
    }
}
