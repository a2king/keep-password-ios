import Foundation
import KeepPasswordCore
import Network
import Observation
import OSLog
import LocalAuthentication
import LocalAuthenticationEmbeddedUI
import UIKit

enum AppVariant {
    #if PERSONAL_TEAM_BUILD
    static let supportsSystemAutofill = false
    #else
    static let supportsSystemAutofill = true
    #endif
}

@MainActor @Observable
final class VaultState {
    private(set) var revision = 0
    private(set) var sessionOpen = false {
        didSet { revision &+= 1; cachedHome = nil }
    }
    private(set) var opened: OpenVault? {
        didSet { revision &+= 1; cachedHome = nil }
    }
    private var catalogPayload: VaultPayload? {
        didSet { revision &+= 1; cachedHome = nil }
    }
    private var cachedFingerprint: String?
    @ObservationIgnored private var hydrateTask: Task<Void, Never>?
    var isUnlocked: Bool { sessionOpen }
    var vaultReady: Bool { sessionOpen && opened != nil }
    private(set) var exists = false
    private(set) var busy = false
    private(set) var deviceUnlockEnabled: Bool?
    private(set) var deviceUnlockIssue: String?
    private(set) var foreground = true
    var space: String? { didSet { cachedHome = nil } }
    var message: String?
    var pendingKeyExport: Data?
    private(set) var binding: SyncBinding?
    private(set) var syncStatusText = ""
    private(set) var syncPending: Bool
    private(set) var lastSync: Date?
    private(set) var canRetryDeviceUnlock = false
    private(set) var shortKeyRetryAfter: Date?
    private var failedShortKeys: Int
    private(set) var recovery: Recovery?
    private(set) var completedRecovery = 0
    private(set) var objectStatus = ""
    private(set) var objectProfiles: [String]
    private(set) var activeObjectProfile: String
    private var objectTask: Task<Void, Never>?
    private var pendingBackup: OpenVault?
    private(set) var authenticatingDevice = false
    private var deviceKeyNeedsRepair = false
    private(set) var importedIDs: Set<UUID>
    private static let objectConfigAccount = "object-backup-config"
    private var recent: [UUID] { didSet { cachedHome = nil } }
    @ObservationIgnored private var cachedHome: HomeSummary?
    @ObservationIgnored weak var authenticationWindow: UIWindow?
    @ObservationIgnored private var warmCredential: WindowCredential?
    @ObservationIgnored private var credentialGeneration = 0
    @ObservationIgnored private var windowAuthentication = false
    private(set) var awaitingActivation = false
    @ObservationIgnored private var unlockTiming: UnlockTiming?
    @ObservationIgnored private var coverShownAt: ContinuousClock.Instant?

    func didPresentAuthenticatedCover() {
        if awaitingActivation, coverShownAt == nil { coverShownAt = .now }
    }

    enum HomeRoute: Hashable { case home, search, items, favorites, codes, audit, sync, tools, add, settings }
    private(set) var pendingHomeRoute: HomeRoute?
    @ObservationIgnored private var previewTap: ContinuousClock.Instant?

    @ObservationIgnored private var previewTouch: ContinuousClock.Instant?
    func notePreviewTouch() {
        guard awaitingActivation, foreground, sessionOpen, previewTouch == nil else { return }
        previewTouch = .now
    }

    func selectHomeRoute(_ route: HomeRoute) {
        guard awaitingActivation, foreground, sessionOpen else { return }
        if previewTap == nil { previewTap = .now }
        pendingHomeRoute = route
    }

    func clearHomeRoute() { pendingHomeRoute = nil }
    func endActivationWait() { awaitingActivation = false }
    private static let timing = Logger(subsystem: "work.keeppassword.ios", category: "Unlock")

    // Retain only the latest successful sample. No IDs, wall-clock times or vault data.
    private struct UnlockTiming: Sendable {
        let start, prepared, verified, decoded, ready: ContinuousClock.Instant

        func milliseconds(to active: ContinuousClock.Instant) -> [String: Double] {
            func ms(_ from: ContinuousClock.Instant, _ to: ContinuousClock.Instant) -> Double {
                let duration = from.duration(to: to).components
                return Double(duration.seconds) * 1000 + Double(duration.attoseconds) / 1e15
            }
            return ["preflightMs": ms(start, prepared), "authenticationAndKeyMs": ms(start, verified),
                    "decodeAndWaitMs": ms(verified, decoded), "summaryMs": ms(decoded, ready),
                    "readyToActiveHomeMs": ms(ready, active), "keyToActiveHomeMs": ms(verified, active)]
        }
    }

    func recordVisibleHome() {
        guard sessionOpen, let sample = unlockTiming else { return }
        unlockTiming = nil
        var values = sample.milliseconds(to: .now)
        values["previewTouchReceived"] = previewTouch == nil ? 0 : 1
        if let previewTouch {
            let elapsed = sample.verified.duration(to: previewTouch).components
            values["keyToPreviewTouchMs"] = Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15
        }
        if let previewTap {
            let elapsed = sample.verified.duration(to: previewTap).components
            values["keyToPreviewTapMs"] = Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15
        }
        previewTouch = nil
        previewTap = nil
        values["windowAuthentication"] = windowAuthentication ? 1 : 0
        if let coverShownAt {
            let elapsed = sample.verified.duration(to: coverShownAt).components
            values["keyToCoverAttachedMs"] = Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15
        }
        coverShownAt = nil
        Self.timing.notice("Unlock timings (ms): \(values.description, privacy: .public)")
        Task.detached(priority: .utility) {
            let file = URL.cachesDirectory.appending(path: "UnlockTiming.json")
            try? JSONEncoder().encode(values).write(to: file, options: [.atomic, .completeFileProtection])
        }
    }
    private var automaticSyncTask: Task<Void, Never>?
    private var restoreRequiresManualSync: Bool
    private var lockGeneration = 0
    private let disk: VaultDisk?
    let profile: String
    var switchTo: String?
    var systemFill: Bool { profile.isEmpty && AppVariant.supportsSystemAutofill }
    var profileName: String { Self.profiles[profile] ?? "主保险库" }
    static var profiles: [String: String] {
        UserDefaults.standard.dictionary(forKey: "vaultProfiles") as? [String: String] ?? [:]
    }

    func addVault(_ name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !busy, !name.isEmpty, name != "主保险库", !Self.profiles.values.contains(name) else {
            message = "请使用不同的保险库名称。"
            return
        }
        let id = UUID().uuidString
        var profiles = Self.profiles
        profiles[id] = name
        UserDefaults.standard.set(profiles, forKey: "vaultProfiles")
        switchTo = id
    }

    private nonisolated let deviceAccount: String
    private var bindingAccount: String { profile + "sync-binding" }
    private func refreshIndex(with payload: VaultPayload) {
        if systemFill { AutofillIndex.refresh(with: payload) }
    }
    private let reachability = NWPathMonitor()
    static let sync: VaultSync = {
        let value = Bundle.main.object(forInfoDictionaryKey: "VaultSyncBaseURL") as? String
        let configured = value.flatMap(URL.init(string:))
        let baseURL = configured.flatMap { $0.scheme == "https" && $0.host != nil ? $0 : nil }
        return VaultSync(baseURL: baseURL ?? VaultSync.productionURL)
    }()

    init(profile: String = "") {
        self.profile = profile
        deviceAccount = profile + VaultKeychain.biometricAccount
        if profile.isEmpty {
            disk = try? (AppVariant.supportsSystemAutofill ? VaultDisk() : VaultDisk.appPrivate())
        } else if let id = UUID(uuidString: profile) {
            disk = try? VaultDisk.appPrivate(profile: id)
        } else { disk = nil }
        self.syncPending = UserDefaults.standard.bool(forKey: profile + "vaultSyncPending")
        self.lastSync = UserDefaults.standard.object(forKey: profile + "vaultLastSync") as? Date
        self.shortKeyRetryAfter = UserDefaults.standard.object(forKey: profile + "shortKeyRetryAfter") as? Date
        self.failedShortKeys = UserDefaults.standard.integer(forKey: profile + "failedShortKeys")
        self.objectProfiles = UserDefaults.standard.stringArray(forKey: profile + "objectBackupProfiles") ?? []
        self.activeObjectProfile = UserDefaults.standard.string(forKey: profile + "activeObjectBackupProfile") ?? ""
        self.importedIDs = Set(
            (UserDefaults.standard.stringArray(forKey: profile + "latestCSVImport") ?? []).compactMap(UUID.init(uuidString:))
        )
        self.recent = (UserDefaults.standard.stringArray(forKey: profile + "recentVaultItems") ?? [])
            .compactMap(UUID.init(uuidString:))
        self.restoreRequiresManualSync = UserDefaults.standard.bool(forKey: profile + "restoreRequiresManualSync")
        refresh()
        reachability.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor [weak self] in
                guard let self, self.syncPending else { return }
                self.scheduleSync()
            }
        }
        reachability.start(queue: DispatchQueue(label: "work.keeppassword.sync-connectivity"))
    }

    deinit { reachability.cancel() }

    var items: [VaultItem] {
        guard sessionOpen else { return [] }
        let entries = opened?.payload.entries ?? catalogPayload?.entries ?? []
        return entries.filter { $0.deletedAt == nil }
    }
    var home: HomeSummary {
        // Observe all inputs even on a cache hit. Locking invalidates the preview immediately.
        let payload = sessionOpen ? (opened?.payload ?? catalogPayload ?? .init()) : .init()
        let scope = space
        let ids = recent
        if let cachedHome { return cachedHome }
        let summary = HomeSummary(payload: payload, space: scope, recentIDs: ids)
        cachedHome = summary
        return summary
    }
    var spaces: [String] { home.spaces }
    var currentItems: [VaultItem] { items.filter { space == nil || $0.space == space } }
    var recentItems: [VaultItem] { home.recent }
    var keyID: String? { opened?.key.id }
    var syncSummary: String {
        if binding == nil { return "设置云同步" }
        if restoreRequiresManualSync || recovery != nil { return "同步暂停 · 等待确认" }
        if syncStatusText.hasPrefix("同步暂停") { return syncStatusText }
        if syncPending { return "有改动待同步" }
        if let lastSync { return "已同步 · \(lastSync.formatted(.relative(presentation: .named)))" }
        return "云同步"
    }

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
            let data = try VaultKeychain.read(account: bindingAccount)
            binding = try data.map { try JSONDecoder().decode(SyncBinding.self, from: $0) }
        } catch { /* Keep the in-memory binding while the device is locked. */ }
    }

    func visit(_ id: UUID) {
        recent.removeAll { $0 == id }
        recent.insert(id, at: 0)
        if recent.count > 30 { recent.removeLast() }
        UserDefaults.standard.set(recent.map(\.uuidString), forKey: profile + "recentVaultItems")
    }

    func setForeground(_ value: Bool) {
        foreground = value
        if !value {
            if authenticatingDevice { lockGeneration += 1 }
            pendingBackup = nil
            objectTask?.cancel()
            automaticSyncTask?.cancel()
            automaticSyncTask = nil
        }
    }

    func lock() {
        lockGeneration += 1
        credentialGeneration &+= 1
        sessionOpen = false
        catalogPayload = nil
        pendingHomeRoute = nil
        previewTouch = nil
        previewTap = nil
        awaitingActivation = false
        coverShownAt = nil
        unlockTiming = nil
        pendingKeyExport = nil
        recovery = nil
        message = nil
        deviceUnlockIssue = nil
        pendingBackup = nil
        hydrateTask?.cancel()
        hydrateTask = nil
        automaticSyncTask?.cancel()
        automaticSyncTask = nil
    }

    private func present(_ result: OpenVault, disk: VaultDisk) throws {
        try disk.storeCatalog(result.payload, keyID: result.key.id)
        opened = result
        catalogPayload = nil
        cachedFingerprint = try disk.vaultFingerprint()
        sessionOpen = true
        refreshIndex(with: result.payload)
    }

    private func startHydration(disk: VaultDisk, key: VaultKey, generation: Int) {
        hydrateTask?.cancel()
        hydrateTask = Task { [weak self] in
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    try disk.unlock(key: key)
                }.value
                guard let self, !Task.isCancelled, self.sessionOpen, self.lockGeneration == generation,
                      self.foreground else { return }
                try disk.storeCatalog(result.payload, keyID: result.key.id)
                self.opened = result
                self.catalogPayload = nil
                self.cachedFingerprint = try disk.vaultFingerprint()
                self.prepareWindowCredential()
                self.refreshIndex(with: result.payload)
                self.didUnlock()
            } catch {
                guard let self, self.sessionOpen, self.lockGeneration == generation else { return }
                self.message = "保险库完整内容尚未载入：\(error.localizedDescription)"
            }
        }
    }

    func unlock(shortKey: String) async {
        guard let disk else { message = VaultError.unavailable.localizedDescription; return }
        if let shortKeyRetryAfter, shortKeyRetryAfter > .now { return }
        await perform { generation in
            let result: OpenVault
            do {
                result = try await Task.detached(priority: .userInitiated) { try disk.unlock(shortKey: shortKey) }.value
            } catch VaultError.wrongKey {
                failedShortKeys = min(10, failedShortKeys + 1)
                UserDefaults.standard.set(failedShortKeys, forKey: profile + "failedShortKeys")
                if failedShortKeys >= 3 {
                    let delay = min(300, 5 * (1 << (failedShortKeys - 3)))
                    shortKeyRetryAfter = Date.now.addingTimeInterval(Double(delay))
                    UserDefaults.standard.set(shortKeyRetryAfter, forKey: profile + "shortKeyRetryAfter")
                }
                throw VaultError.wrongKey
            }
            guard generation == lockGeneration else { return }
            clearShortKeyRetry()
            #if DEBUG && targetEnvironment(simulator) && PERSONAL_TEAM_BUILD
            if ProcessInfo.processInfo.arguments.contains("-simulateUnlockPreview") {
                awaitingActivation = true
            }
            #endif
            try present(result, disk: disk)
            if deviceKeyNeedsRepair { await repairDeviceKey(result.key) }
        }
        didUnlock()
    }

    private func clearShortKeyRetry() {
        guard failedShortKeys != 0 || shortKeyRetryAfter != nil else { return }
        failedShortKeys = 0
        shortKeyRetryAfter = nil
        UserDefaults.standard.removeObject(forKey: profile + "failedShortKeys")
        UserDefaults.standard.removeObject(forKey: profile + "shortKeyRetryAfter")
    }

    func initialize(shortKey: String, restored: OpenVault? = nil, cloud: SyncBinding? = nil,
                    pairingID: String? = nil) async {
        guard let disk else { message = VaultError.unavailable.localizedDescription; return }
        await perform { generation in
            guard !disk.exists else { throw VaultError.alreadyExists }
            try Task.checkCancellation()
            if let cloud {
                try VaultKeychain.write(JSONEncoder().encode(cloud), account: bindingAccount)
            } else if binding != nil {
                try VaultKeychain.delete(account: bindingAccount)
                binding = nil
                syncStatusText = ""
            }
            let result: OpenVault
            do {
                result = try await Task.detached(priority: .userInitiated) {
                    try disk.create(shortKey: shortKey, key: restored?.key, payload: restored?.payload ?? .init())
                }.value
            } catch {
                if cloud != nil { try? VaultKeychain.delete(account: bindingAccount) }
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
                try present(result, disk: disk)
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
            clearShortKeyRetry()
            invalidateWindowCredential()
            try present(restored, disk: disk)
            if deviceKeyNeedsRepair { await repairDeviceKey(restored.key) }
        }
        didUnlock()
    }

    func deviceUnlock() async {
        guard let disk, foreground, !sessionOpen else { return }
        await perform { generation in
            let shared = systemFill
            deviceUnlockIssue = nil
            canRetryDeviceUnlock = false
            authenticatingDevice = true
            defer { authenticatingDevice = false }
            let start = ContinuousClock.now
            let preparation = Task.detached(priority: .userInitiated) {
                let open = try disk.prepareKeyUnlock()
                return (open, ContinuousClock.now)
            }
            defer { preparation.cancel() }
            do {
                let key: VaultKey
                windowAuthentication = false
                if let credential = warmCredential, credential.supportsWindowAuthorization,
                   let window = authenticationWindow,
                   window.windowScene?.activationState == .foregroundActive {
                    warmCredential = nil
                    guard try VaultKeychain.isDeviceUnlockEnabled(shared: shared, account: deviceAccount) else {
                        throw DeviceUnlockError.notEnabled
                    }
                    windowAuthentication = true
                    key = try await credential.unlock(in: window)
                } else {
                    key = try await Task.detached(priority: .userInitiated) { [deviceAccount] in
                        try await VaultKeychain.biometricDeviceKey(shared: shared, account: deviceAccount)
                    }.value
                }
                let verified = ContinuousClock.now
                guard foreground, lockGeneration == generation else { return }
                do {
                    let scope = space
                    let ids = recent
                    let fingerprint = try disk.vaultFingerprint()
                    if let cached = opened, cached.key.id == key.id, cachedFingerprint == fingerprint {
                        let summary = HomeSummary(payload: cached.payload, space: scope, recentIDs: ids)
                        unlockTiming = UnlockTiming(start: start, prepared: verified, verified: verified,
                                                    decoded: verified, ready: .now)
                        awaitingActivation = true
                        sessionOpen = true
                        catalogPayload = nil
                        cachedHome = summary
                        prepareWindowCredential()
                        deviceKeyNeedsRepair = false
                        clearShortKeyRetry()
                        refreshIndex(with: cached.payload)
                    } else if let payload = try? disk.loadCatalog() {
                        let summary = HomeSummary(payload: payload, space: scope, recentIDs: ids)
                        unlockTiming = UnlockTiming(start: start, prepared: verified, verified: verified,
                                                    decoded: verified, ready: .now)
                        awaitingActivation = true
                        sessionOpen = true
                        catalogPayload = payload
                        cachedFingerprint = fingerprint
                        cachedHome = summary
                        deviceKeyNeedsRepair = false
                        clearShortKeyRetry()
                        refreshIndex(with: payload)
                        startHydration(disk: disk, key: key, generation: generation)
                    } else {
                        let (result, summary, prepared, decoded) = try await Task.detached(priority: .userInitiated) {
                            let (open, prepared) = try await preparation.value
                            let result = try open(key)
                            let decoded = ContinuousClock.now
                            let summary = HomeSummary(payload: result.payload, space: scope, recentIDs: ids)
                            return (result, summary, prepared, decoded)
                        }.value
                        guard foreground, lockGeneration == generation else { return }
                        try disk.storeCatalog(result.payload, keyID: result.key.id)
                        unlockTiming = UnlockTiming(start: start, prepared: prepared, verified: verified,
                                                    decoded: decoded, ready: .now)
                        awaitingActivation = true
                        try present(result, disk: disk)
                        cachedHome = summary
                        prepareWindowCredential()
                        deviceKeyNeedsRepair = false
                        clearShortKeyRetry()
                    }
                } catch VaultError.wrongKey {
                    guard lockGeneration == generation else { return }
                    deviceKeyNeedsRepair = true
                    deviceUnlockIssue = "Face ID 已通过。请用短密钥验证一次，系统会自动更新保险库的 Face ID 密钥。"
                } catch {
                    guard lockGeneration == generation else { return }
                    deviceUnlockIssue = "Face ID 已通过，但暂时无法读取保险库：\(error.localizedDescription)"
                }
            } catch DeviceUnlockError.notEnabled {
                canRetryDeviceUnlock = false
            } catch DeviceUnlockError.cancelled, DeviceUnlockError.authenticationFailed {
                guard lockGeneration == generation else { return }
                canRetryDeviceUnlock = (try? VaultKeychain.isDeviceUnlockEnabled(shared: shared, account: deviceAccount)) == true
            } catch {
                guard lockGeneration == generation else { return }
                deviceUnlockIssue = error.localizedDescription
            }
        }
        didUnlock()
    }

    func changeShortKey(current: String, new: String) async -> Bool {
        guard let disk, vaultReady, VaultDisk.validNumericShortKey(new) else { return false }
        var changed = false
        await perform { _ in
            try await Task.detached(priority: .userInitiated) { try disk.changeShortKey(current: current, new: new) }.value
            changed = true
        }
        return changed
    }

    private func prepareWindowCredential() {
        credentialGeneration &+= 1
        let generation = credentialGeneration
        let identifier = "kp.window.v1." + deviceAccount
        warmCredential = nil
        Task { [weak self] in
            do {
                let right = try await WindowCredential.freshRight(identifier: identifier)
                guard let self, generation == self.credentialGeneration, self.foreground,
                      let key = self.opened?.key else { return }
                let wrapped = try await WindowCredential.seal(key, with: right)
                guard generation == self.credentialGeneration, self.foreground, self.opened?.key.id == key.id else { return }
                self.warmCredential = wrapped
            } catch {
                Self.timing.notice("Window authorization unavailable; next unlock uses Keychain")
            }
        }
    }

    private func invalidateWindowCredential() {
        credentialGeneration &+= 1
        warmCredential = nil
    }

    private func repairDeviceKey(_ key: VaultKey) async {
        invalidateWindowCredential()
        deviceKeyNeedsRepair = true
        let shared = systemFill
        do {
            try await Task.detached(priority: .userInitiated) { [deviceAccount] in
                try VaultKeychain.enableDeviceKey(key, shared: shared, account: deviceAccount)
            }.value
            deviceKeyNeedsRepair = false
            deviceUnlockEnabled = true
            deviceUnlockIssue = nil
        } catch {
            deviceUnlockEnabled = try? VaultKeychain.isDeviceUnlockEnabled(shared: shared, account: deviceAccount)
            if opened != nil { message = "Face ID 密钥更新失败：\(error.localizedDescription)" }
        }
    }

    func refreshDeviceUnlockStatus() {
        do {
            deviceUnlockEnabled = try VaultKeychain.isDeviceUnlockEnabled(shared: systemFill, account: deviceAccount)
        } catch {
            deviceUnlockEnabled = nil
            message = error.localizedDescription
        }
    }

    func setDeviceUnlockEnabled(_ enabled: Bool) async {
        guard let key = opened?.key, deviceUnlockEnabled != enabled else { return }
        invalidateWindowCredential()
        await perform { generation in
            let shared = systemFill
            try await Task.detached { [deviceAccount] in
                if enabled {
                    try VaultKeychain.enableDeviceKey(key, shared: shared, account: deviceAccount)
                } else {
                    try VaultKeychain.delete(account: deviceAccount, shared: shared)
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
                item.recordChanges(from: payload.entries[index])
                payload.entries[index] = item
            } else {
                payload.entries.append(item)
            }
            if !item.space.isEmpty, !payload.spaces.contains(item.space) { payload.spaces.append(item.space) }
            for tag in item.tags where !payload.tags.contains(tag) { payload.tags.append(tag) }
        }
    }

    func remove(_ ids: Set<UUID>) throws {
        let time = VaultPayload.timestamp()
        var trash = try loadRecentlyDeleted()
        let removed = items.filter { ids.contains($0.id) }
        let removedIDs = Set(removed.map(\.id))
        trash.removeAll { removedIDs.contains($0.id) }
        trash += removed.map { original in
            var item = original
            item.deletedAt = time
            return item
        }
        try change(recentlyDeleted: trash) { payload in
            for index in payload.entries.indices where ids.contains(payload.entries[index].id) {
                payload.entries[index].remove(at: time)
            }
        }
    }

    func loadRecentlyDeleted() throws -> [VaultItem] {
        guard !busy, let disk, sessionOpen, let opened else { throw VaultError.unavailable }
        let tombstones = Dictionary(uniqueKeysWithValues: opened.payload.entries.compactMap { item in
            item.deletedAt.map { (item.id, $0) }
        })
        return try disk.recentlyDeleted(key: opened.key)
            .filter { item in item.deletedAt.map { tombstones[item.id] == $0 } ?? false }
            .sorted { ($0.deletedAt ?? "") > ($1.deletedAt ?? "") }
    }

    func recoverDeleted(_ id: UUID) throws {
        let trash = try loadRecentlyDeleted()
        guard var recovered = trash.first(where: { $0.id == id }) else { return }
        recovered.deletedAt = nil
        recovered.updatedAt = VaultPayload.timestamp()
        try change(recentlyDeleted: trash.filter { $0.id != id }) { payload in
            guard let index = payload.entries.firstIndex(where: { $0.id == id }) else { return }
            payload.entries[index] = recovered
        }
    }

    func previousBackup() throws -> Data {
        guard vaultReady, let disk else { throw VaultError.unavailable }
        return try disk.previousBackup()
    }

    func previewRestore(file: Data, keyFile: Data?, restoredKey: VaultKey? = nil) throws -> RestorePreview {
        guard vaultReady, let opened else { throw VaultError.noVault }
        let key = try restoredKey ?? keyFile.map { try VaultKey(file: $0) } ?? opened.key
        let payload = try VaultArchive(file: file).open(key: key)
        return RestorePreview(current: opened.payload, restored: payload)
    }

    func importCSV(_ items: [VaultItem]) throws {
        try change { $0.entries.append(contentsOf: items) }
        importedIDs = Set(items.map(\.id))
        UserDefaults.standard.set(importedIDs.map(\.uuidString), forKey: profile + "latestCSVImport")
    }

    func undoCSVImport() throws {
        try remove(importedIDs)
        importedIDs = []
        UserDefaults.standard.removeObject(forKey: profile + "latestCSVImport")
    }

    func change(recentlyDeleted: [VaultItem]? = nil, _ mutation: (inout VaultPayload) -> Void) throws {
        guard !busy, let disk, sessionOpen, var vault = opened else { throw VaultError.unavailable }
        mutation(&vault.payload)
        if binding != nil { setSyncPending(true) }
        try disk.save(vault, recentlyDeleted: recentlyDeleted)
        opened = vault
        catalogPayload = nil
        cachedFingerprint = try? disk.vaultFingerprint()
        refreshIndex(with: vault.payload)
        scheduleObjectBackup(vault)
        scheduleSync()
    }

    func didUnlock() {
        guard sessionOpen, opened != nil, !busy else { return }
        if systemFill, let opened {
            do {
                let pending = try PasskeyInbox.pending(key: opened.key)
                if !pending.isEmpty {
                    try change { payload in
                        let ids = Set(payload.entries.map(\.id))
                        payload.entries += pending.map(\.1).filter { !ids.contains($0.id) }
                    }
                    for (url, _) in pending { try? FileManager.default.removeItem(at: url) }
                }
            } catch { message = "通行密钥尚未合并，请保留当前保险库并重试。\(error.localizedDescription)" }
        }
        if systemFill, let pending = try? FillAssociationQueue.pending(), !pending.isEmpty {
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
        guard automaticSyncTask == nil, foreground, binding != nil, sessionOpen, opened != nil,
              !restoreRequiresManualSync, recovery == nil else { return }
        automaticSyncTask = Task {
            defer { if !Task.isCancelled { automaticSyncTask = nil } }
            for delay in [1, 4, 15, 45] {
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                guard foreground, sessionOpen, opened != nil, !restoreRequiresManualSync, recovery == nil else { return }
                if busy { continue }
                var retry = false
                await perform { generation in
                    do { try await sync(generation: generation) }
                    catch let error as URLError { retry = error.code != .cancelled }
                    catch let error as SyncFailure { retry = error.status == 429 || (500...599).contains(error.status) }
                    catch { }
                }
                if !retry { return }
            }
        }
    }

    func toggleFavorite(_ id: UUID) {
        guard vaultReady, var item = items.first(where: { $0.id == id }) else { return }
        item.favorite.toggle()
        do { try save(item) } catch { message = error.localizedDescription }
    }

    func moveItems(_ ids: Set<UUID>, to destination: String) throws {
        try change { payload in
            let timestamp = VaultPayload.timestamp()
            for index in payload.entries.indices
            where payload.entries[index].deletedAt == nil && ids.contains(payload.entries[index].id) {
                payload.entries[index].space = destination
                payload.entries[index].updatedAt = timestamp
            }
        }
    }

    func renameGrouping(_ previous: String, to name: String, isSpace: Bool) throws {
        guard !name.isEmpty, previous != name else { return }
        try change { payload in
            let timestamp = VaultPayload.timestamp()
            if isSpace {
                payload.spaces = Array(Set(payload.spaces.map { $0 == previous ? name : $0 })).sorted()
            } else {
                payload.tags = Array(Set(payload.tags.map { $0 == previous ? name : $0 })).sorted()
            }
            for index in payload.entries.indices where payload.entries[index].deletedAt == nil {
                if isSpace && payload.entries[index].space == previous {
                    payload.entries[index].space = name
                } else if !isSpace && payload.entries[index].tags.contains(previous) {
                    payload.entries[index].tags = Array(Set(payload.entries[index].tags.map { $0 == previous ? name : $0 })).sorted()
                } else { continue }
                payload.entries[index].updatedAt = timestamp
            }
        }
        if isSpace && space == previous { space = name }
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
            try VaultKeychain.write(JSONEncoder().encode(bound), account: bindingAccount)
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
            try VaultKeychain.delete(account: bindingAccount)
            self.binding = nil
            setRestoreSyncPause(false)
            setSyncPending(false)
            lastSync = nil
            UserDefaults.standard.removeObject(forKey: profile + "vaultLastSync")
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
            invalidateWindowCredential()
            try present(vault, disk: disk)
            self.recovery = nil
            completedRecovery += 1
            try await sync(generation: generation)
        }
    }

    func restore(file: Data, keyFile: Data?, shortKey: String, restoredKey: VaultKey? = nil,
                 preview: RestorePreview? = nil) async {
        guard let disk else { return }
        await perform { generation in
            let verified = try await Task.detached { try disk.unlock(shortKey: shortKey) }.value
            if let preview, !preview.matchesCurrent(verified.payload) {
                message = "保险库内容已变化，请重新预览还原。"
                return
            }
            let key = try restoredKey ?? keyFile.map { try VaultKey(file: $0) } ?? verified.key
            let payload = try VaultArchive(file: file).open(key: key)
            guard generation == lockGeneration else { return }
            let restored = OpenVault(key: key, payload: payload)
            let refreshDeviceKey = key.id != verified.key.id && shouldKeepDeviceUnlock()
            try await Task.detached { try disk.replace(restored, shortKey: shortKey) }.value
            if refreshDeviceKey { await repairDeviceKey(key) }
            guard generation == lockGeneration else { return }
            invalidateWindowCredential()
            try present(restored, disk: disk)
            if binding != nil {
                setRestoreSyncPause(true)
                syncStatusText = "已恢复本机备份。请在确认内容后手动同步。"
            }
        }
    }

    private func shouldKeepDeviceUnlock() -> Bool {
        if deviceKeyNeedsRepair { return true }
        return (try? VaultKeychain.isDeviceUnlockEnabled(shared: systemFill, account: deviceAccount)) ?? false
    }

    func saveObjectConfig(_ configuration: ObjectBackupConfiguration) throws {
        try configuration.validate()
        try VaultKeychain.write(JSONEncoder().encode(configuration), account: objectConfigAccount)
    }

    func objectConfig() -> ObjectBackupConfiguration? {
        guard let data = try? VaultKeychain.read(account: objectConfigAccount) else { return nil }
        return try? JSONDecoder().decode(ObjectBackupConfiguration.self, from: data)
    }

    private var objectConfigAccount: String {
        activeObjectProfile.isEmpty ? profile + Self.objectConfigAccount : profile + Self.objectConfigAccount + "." + activeObjectProfile
    }

    func selectObjectProfile(_ name: String) {
        guard name.isEmpty || objectProfiles.contains(name) else { return }
        if name != activeObjectProfile {
            pendingBackup = nil
            objectTask?.cancel()
            objectStatus = ""
        }
        activeObjectProfile = name
        UserDefaults.standard.set(name, forKey: profile + "activeObjectBackupProfile")
    }

    func addObjectProfile(_ proposedName: String) {
        let name = proposedName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.utf8.count <= 60 else { message = "请输入 60 字节以内的配置名称。"; return }
        if !objectProfiles.contains(name) {
            objectProfiles.append(name)
            objectProfiles.sort()
            UserDefaults.standard.set(objectProfiles, forKey: profile + "objectBackupProfiles")
        }
        selectObjectProfile(name)
    }

    private func scheduleObjectBackup(_ session: OpenVault) {
        guard foreground, objectConfig()?.automatic == true else { return }
        pendingBackup = session
        guard objectTask == nil else { return }
        objectTask = Task {
            defer { objectTask = nil }
            while let snapshot = pendingBackup, let configuration = objectConfig(),
                  configuration.automatic, foreground, sessionOpen, opened != nil, !Task.isCancelled {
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
            try Task.checkCancellation()
            guard generation == lockGeneration else { return }
            if result.payload != opened.payload {
                try disk.save(result)
                self.opened = result
                catalogPayload = nil
                cachedFingerprint = try? disk.vaultFingerprint()
                scheduleObjectBackup(result)
                refreshIndex(with: result.payload)
            }
            setRestoreSyncPause(false)
            setSyncPending(false)
            lastSync = .now
            UserDefaults.standard.set(lastSync, forKey: profile + "vaultLastSync")
            syncStatusText = "已同步 · \(Date.now.formatted(date: .omitted, time: .shortened))"
        } catch {
            syncStatusText = "同步暂停 · \(error.localizedDescription)"
            throw error
        }
    }

    private func setSyncPending(_ value: Bool) {
        syncPending = value
        UserDefaults.standard.set(value, forKey: profile + "vaultSyncPending")
    }

    private func setRestoreSyncPause(_ value: Bool) {
        restoreRequiresManualSync = value
        UserDefaults.standard.set(value, forKey: profile + "restoreRequiresManualSync")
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

// A per-process ciphertext only. The system stores its biometric-bound key pair,
// never an additional copy of the vault key. Each use requires a new authorization.
@MainActor
private struct WindowCredential {
    private static let algorithm = SecKeyAlgorithm.eciesEncryptionStandardVariableIVX963SHA256AESGCM
    private let ciphertext: Data
    private let right: LAPersistedRight

    static func freshRight(identifier: String) async throws -> LAPersistedRight {
        let store = LARightStore.shared
        if let existing = try? await store.right(forIdentifier: identifier) {
            try await store.removeRight(existing)
        }
        return try await store.saveRight(LARight(requirement: .biometryCurrentSet), identifier: identifier)
    }

    static func seal(_ key: VaultKey, with right: LAPersistedRight) async throws -> Self {
        guard right.key.publicKey.canEncrypt(using: algorithm), right.key.canDecrypt(using: algorithm) else {
            throw VaultError.unavailable
        }
        let ciphertext = try await right.key.publicKey.encrypt(key.export(), algorithm: algorithm)
        return Self(ciphertext: ciphertext, right: right)
    }

    // The window method is an Objective-C category in LocalAuthenticationEmbeddedUI.
    // A missing selector raises an Objective-C exception outside Swift error handling.
    var supportsWindowAuthorization: Bool {
        right.responds(to: #selector(LARight.authorize(localizedReason:in:completion:)))
    }

    func unlock(in window: UIWindow) async throws -> VaultKey {
        do {
            guard right.state != .authorized else { throw DeviceUnlockError.authenticationFailed }
            try await right.authorize(localizedReason: "解锁密码箱", in: window)
            guard right.state == .authorized else { throw DeviceUnlockError.authenticationFailed }
            let bytes = try await right.key.decrypt(ciphertext, algorithm: Self.algorithm)
            await right.deauthorize()
            return try VaultKey(file: bytes)
        } catch {
            await right.deauthorize()
            throw DeviceUnlockError.authenticationFailed
        }
    }
}
