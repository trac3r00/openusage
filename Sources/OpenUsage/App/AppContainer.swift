import Foundation
import Observation

@MainActor
@Observable
final class AppContainer {
    typealias RuntimeFactory = @MainActor ([Account], [ProviderRuntime]) -> [ProviderRuntime]

    let accounts: AccountStore
    let layout: LayoutStore
    let dataStore: WidgetDataStore
    let renaming: AccountRenameStore
    let popover = PopoverState()
    let hideFromScreenShare: HideFromScreenShareSetting
    let telemetry: TelemetryRecorder
    let hubs: CLIProxyHubSync
    let localSpend = LocalSpendStore()
    private(set) var isRefreshingNow = false
    @ObservationIgnored private let makeRuntimes: RuntimeFactory
    @ObservationIgnored private var refreshTask: Task<Void, Never>?

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let claudeSessions: ClaudeSessions
    @ObservationIgnored private let quotaNotifications = QuotaNotificationEvaluator()
    #if OPENUSAGE_DEVELOPMENT
    @ObservationIgnored var demo: DemoSession?
    #endif

    init(
        accounts: AccountStore = AccountStore(),
        defaults: UserDefaults = .standard,
        http: any HTTPClient = URLSessionHTTPClient(),
        telemetry sink: any TelemetrySink,
        telemetryDefaults: UserDefaults,
        runtimeFactory: RuntimeFactory? = nil
    ) {
        self.accounts = accounts
        self.defaults = defaults
        self.hideFromScreenShare = HideFromScreenShareSetting(defaults: defaults)
        let claudeSessions = ClaudeSessions(defaults: defaults)
        self.claudeSessions = claudeSessions
        let hubGate = CLIProxyHubGate()
        let hubs = CLIProxyHubSync(accounts: accounts, client: CLIProxyHubClient(http: http, gate: hubGate))
        self.hubs = hubs
        let makeRuntimes: RuntimeFactory = runtimeFactory ?? { currentAccounts, existing in
            ProviderCatalog.make(
                accounts: currentAccounts, vault: accounts.credentialVault, hubKeys: accounts.hubKeys, http: http, hubGate: hubGate,
                hubLoginMissing: { await hubs.relist($0) },
                claudeSessions: claudeSessions, reusing: existing.compactMap { $0 as? AccountProviderRuntime }
            )
        }
        self.makeRuntimes = makeRuntimes
        let providers = makeRuntimes(accounts.accounts, [])
        let registry = WidgetRegistry.from(providers)
        let layout = LayoutStore(registry: registry, defaults: defaults)
        let dataStore = WidgetDataStore(registry: registry, providers: providers, defaults: defaults)
        self.layout = layout
        self.dataStore = dataStore
        self.renaming = AccountRenameStore(accounts: accounts)
        let telemetry = TelemetryRecorder(
            sink: sink,
            defaults: telemetryDefaults,
            snapshot: { [accounts, layout] in
                TelemetryConfigSnapshot(
                    accounts: accounts.accounts,
                    enabledMetricIDs: layout.visibleDescriptors.map(\.kindScopedKey)
                )
            }
        )
        self.telemetry = telemetry
        accounts.didChange = { [weak self] in self?.syncAccounts() }
        localSpend.bindHostData(
            accounts: { [weak self] in
                guard let self else { return [] }
                return self.accounts.accounts.map { HostSyncedAccount(cardID: $0.cardID, kind: $0.kind, label: $0.label) }
            },
            snapshots: { [weak self] in
                guard let self else { return [] }
                let localIDs = Set(self.accounts.accounts.map(\.cardID))
                return localIDs.compactMap { self.dataStore.snapshots[$0] }
            },
            settings: { [weak self] in
                guard let self else { return nil }
                return MultiHostSyncSettings.captureSettings(
                    defaults: self.defaults,
                    menuBarLimit: self.layout.menuBarLimit,
                    menuBarPriorityOnly: self.layout.menuBarPriorityOnly,
                    unifiedProviderKinds: self.layout.state.unifiedProviderKinds
                )
            }
        )
        localSpend.onPeersUpdated = { [weak self] payloads in
            self?.applySyncedPeers(payloads)
        }
    }

    func removeAccount(providerID: String) throws {
        if let account = accounts.account(cardID: providerID) {
            let key = HostSyncedAccount.makeMatchKey(kind: account.kind, label: account.label)
            MultiHostSyncSettings.recordTombstone(matchKey: key, in: defaults)
            try accounts.remove(account.id)
            localSpend.publishCurrentHostPayload()
            return
        }
        if let provider = layout.provider(id: providerID), provider.peerHost != nil {
            let key = HostSyncedAccount.makeMatchKey(kind: provider.kind, label: provider.accountLabel ?? "")
            MultiHostSyncSettings.recordTombstone(matchKey: key, in: defaults)
            rebuildProviders(peerPayloads: localSpend.peerPayloads)
            localSpend.publishCurrentHostPayload()
        }
    }

    func markSettingsUpdated() {
        MultiHostSyncSettings.setSettingsUpdatedAt(Date(), in: defaults)
        localSpend.publishCurrentHostPayload()
    }

    deinit {
        refreshTask?.cancel()
    }

    func resetClaim(for providerID: String) -> ResetClaimService? {
        guard let runtime = dataStore.providersByID[providerID] else { return nil }
        var expiries: [Date] = []
        if case .values(_, _, let dates)? = dataStore.snapshots[providerID]?.line(label: MetricLine.resetsLabel) {
            expiries = dates
        }
        let rereadsResets = runtime.provider.kind == .zai
        return runtime.resetClaimService(expiries: expiries) { [dataStore] in
            await dataStore.refresh(providerID: providerID, force: true, rereadHourly: rereadsResets)
        }
    }

    /// OpenCode supports both sign-in methods. Only a saved Go key can be replaced in place.
    func signsInWithKey(_ providerID: String) async -> Bool {
        guard let runtime = dataStore.providersByID[providerID] as? AccountProviderRuntime,
              runtime.account.kind == .opencodeGo, runtime.account.hub == nil,
              case .apiKey? = try? await runtime.loadCredential() else { return false }
        return true
    }

    /// Saves a pasted key only once the account's usage read accepts it and the account is still added,
    /// so a refused key never replaces one that works and a removed account's key never comes back.
    func replaceKey(_ key: String, for providerID: String) async throws {
        try await replaceCredential(.apiKey(key.trimmed), for: providerID)
    }

    /// Keeps the account, its name and its place: only the sign-in changes, once its usage read works.
    func replaceCredential(_ credential: AccountCredential, for providerID: String) async throws {
        guard let runtime = dataStore.providersByID[providerID] as? AccountProviderRuntime else { return }
        let account = runtime.account
        if let signedIn = credential.signInIdentity,
           let savedIdentity = try? accounts.credential(for: account.id)?.signInIdentity, savedIdentity != signedIn {
            throw ProviderError.unavailable("That's a different account. Sign in to this one, or use Add New Account.")
        }
        try accounts.checkForDuplicate(credential, kind: account.kind, organization: account.organization, excluding: account.id)
        // The new sign-in reads into its own runtime and vault: the previous sign-in's history and plan
        // can't be reused, and a refused token can't fall back on the stored one.
        let provisional = InMemoryCredentialVault()
        try provisional.save(credential, for: account.id)
        let replacement = AccountProviderRuntime(account: account, vault: provisional, http: runtime.http, claudeSessions: claudeSessions)
        replacement.antigravityUsage = runtime.antigravityUsage
        replacement.isCheckingNewSignIn = true
        let snapshot: ProviderSnapshot
        do {
            snapshot = try await replacement.readSnapshot(using: credential)
        } catch ProviderError.keyRejected(let message) {
            throw ProviderError.unavailable(message)
        }
        try Task.checkCancellation()
        await runtime.stopRenewals()
        do {
            try Task.checkCancellation()
            guard let current = dataStore.providersByID[providerID] else { return }
            guard current === runtime else {
                throw ProviderError.unavailable("This account’s sign-in changed while OpenUsage was checking it. Try again.")
            }
            // A read can renew the sign-in, so what's saved is what the read ended on.
            try accounts.replaceCredential(provisional.load(account.id) ?? credential, for: account.id)
            replacement.adopt(accounts.credentialVault)
            replacement.account = runtime.account // The account may have been renamed during the read.
            dataStore.replaceProvider(replacement, snapshot: snapshot)
        } catch {
            runtime.resumeRenewals()
            throw error
        }
    }

    /// Once the new sign-in reads usage, the sign-in sheet closes and the panel shows the Default Tab.
    func signInAgain(_ credential: AccountCredential, for providerID: String) async throws {
        try await replaceCredential(credential, for: providerID)
        popover.showDashboard(on: .preferred(in: defaults))
    }

    /// Saves a hub's new management key once the hub accepts it, then refreshes the hub's accounts.
    func replaceHubKey(_ key: String, for hubID: UUID) async throws {
        try await hubs.replaceKey(key, for: hubID)
        await dataStore.refresh(providerIDs: accounts.accounts(onHub: hubID).map(\.cardID), force: true)
    }

    /// The Refresh button: every hub's login list is read first, so a login turned off on its hub is gone
    /// before the usage read instead of failing in it. A press while one runs does nothing.
    func refreshNow() async {
        guard !isRefreshingNow else { return }
        isRefreshingNow = true
        defer { isRefreshingNow = false }
        localSpend.refresh(accountKinds: Set(accounts.accounts.map(\.kind)))
        await hubs.syncDue(maxAge: 0)
        await dataStore.refreshAll(force: true)
        localSpend.publishCurrentHostPayload()
    }

    func startRefreshing() {
        guard refreshTask == nil else { return }
        refreshTask = Task { [hubs, dataStore, localSpend, accounts, quotaNotifications, layout, defaults, telemetry] in
            while !Task.isCancelled {
                localSpend.refresh(accountKinds: Set(accounts.accounts.map(\.kind)))
                await hubs.syncDue()
                await dataStore.refreshAll()
                localSpend.publishCurrentHostPayload()
                await quotaNotifications.evaluate(
                    layout.visibleDescriptors,
                    data: dataStore.data(for:),
                    isOn: { defaults.bool(forKey: $0.settingKey) },
                    now: Date(),
                    providerName: { id in layout.provider(id: id)?.fullName ?? id }
                )
                telemetry.tick()
                let next = ContinuousClock.now + .seconds(RefreshSetting.interval)
                try? await Task.sleep(until: next - .seconds(RefreshSetting.interval / 2), clock: .continuous)
                guard !Task.isCancelled else { return }
                await dataStore.refreshHourlyReads()
                try? await Task.sleep(until: next, clock: .continuous)
            }
        }
    }

    private func syncAccounts() {
        rebuildProviders(peerPayloads: localSpend.peerPayloads)
        localSpend.refresh(accountKinds: Set(accounts.accounts.map(\.kind)))
    }

    private func applySyncedPeers(_ payloads: [HostSpendPayload]) {
        let incomingTombstones = payloads.flatMap { $0.deletedAccounts ?? [] }
        if !incomingTombstones.isEmpty {
            let mergedTombstones = MultiHostSyncSettings.mergeTombstones(incomingTombstones, in: defaults)
            let deletedKeys = Set(mergedTombstones.map(\.matchKey))
            let toRemove = accounts.accounts.filter {
                deletedKeys.contains(HostSyncedAccount.makeMatchKey(kind: $0.kind, label: $0.label))
            }
            for account in toRemove {
                try? accounts.remove(account.id)
            }
        }
        rebuildProviders(peerPayloads: payloads)
    }

    private func applySyncedSettings(_ settings: HostSyncedSettings) {
        defaults.set(settings.appearance, forKey: AppearanceSetting.key)
        AppearanceSetting.applyCurrent()
        defaults.set(settings.timeFormat, forKey: TimeFormatSetting.key)
        defaults.set(settings.defaultDashboardTab, forKey: DashboardTab.defaultKey)
        if let tab = DashboardTab(rawValue: settings.defaultDashboardTab) {
            popover.dashboardTab = tab
        }
        if let style = WidgetDisplayMode(rawValue: settings.meterStyle) {
            dataStore.meterStyle = style
        }
        if let resetMode = ResetDisplayMode(rawValue: settings.resetDisplayMode) {
            dataStore.resetDisplayMode = resetMode
        }
        dataStore.showsPaceMarks = settings.showsPaceMarks
        let limit = MenuBarLimit(rawValue: settings.menuBarLimit) ?? .iconOnly
        let unified = Set(settings.unifiedProviderKinds.compactMap(ProviderKind.init(rawValue:)))
        layout.applySyncedSettings(
            menuBarLimit: limit,
            menuBarPriorityOnly: settings.menuBarPriorityOnly,
            unifiedProviderKinds: unified
        )
        defaults.set(settings.totalSpendEnabled, forKey: TotalSpendSetting.enabledKey)
        defaults.set(settings.totalSpendPeriod, forKey: TotalSpendSetting.periodKey)
        defaults.set(settings.totalSpendMetric, forKey: TotalSpendSetting.metricKey)
        defaults.set(settings.criticalAlert, forKey: PaceMilestone.critical.settingKey)
        defaults.set(settings.warningAlert, forKey: PaceMilestone.warning.settingKey)
        defaults.set(settings.burningFastAlert, forKey: PaceMilestone.burningFast.settingKey)
        defaults.set(settings.useItOrLoseIt, forKey: PaceMilestone.useItOrLoseIt.settingKey)
        hideFromScreenShare.isEnabled = settings.hideUsageWhileScreenSharing
        MultiHostSyncSettings.setSettingsUpdatedAt(settings.updatedAt, in: defaults)
    }

    private func rebuildProviders(peerPayloads: [HostSpendPayload]) {
        let previous = dataStore.providersByID
        let localRuntimes = makeRuntimes(accounts.accounts, Array(previous.values))
        let localAccounts = accounts.accounts.map { HostSyncedAccount(cardID: $0.cardID, kind: $0.kind, label: $0.label) }
        let merged = MultiHostSyncMerger.mergeProviders(
            localHostID: localSpend.hostID,
            localAccounts: localAccounts,
            localSnapshots: dataStore.snapshots,
            localTombstones: MultiHostSyncSettings.tombstones(in: defaults),
            localSettingsUpdatedAt: MultiHostSyncSettings.settingsUpdatedAt(in: defaults),
            peerPayloads: peerPayloads
        )
        if let newestSettings = merged.newestPeerSettings {
            applySyncedSettings(newestSettings)
        }

        var remoteRuntimes: [RemotePeerProviderRuntime] = []
        for synced in merged.remoteOnlyAccounts {
            if let existing = previous[synced.syncedCardID] as? RemotePeerProviderRuntime {
                existing.update(snapshot: synced.snapshot)
                remoteRuntimes.append(existing)
            } else {
                remoteRuntimes.append(RemotePeerProviderRuntime(synced: synced))
            }
        }

        let providers: [ProviderRuntime] = localRuntimes + remoteRuntimes
        let registry = WidgetRegistry.from(providers)
        layout.apply(registry: registry)
        if let id = popover.customizeProviderID, registry.provider(id: id) == nil {
            popover.customizeProviderID = nil
        }
        dataStore.apply(providers: providers, registry: registry)
        for (localID, snapshot) in merged.fresherLocalSnapshots {
            dataStore.applyRemoteSnapshot(snapshot, for: localID)
        }
        for synced in merged.remoteOnlyAccounts {
            dataStore.applyRemoteSnapshot(synced.snapshot, for: synced.syncedCardID)
        }
        localSpend.publishCurrentHostPayload()
        for runtime in localRuntimes where previous[runtime.provider.id] !== runtime {
            Task { await dataStore.refresh(providerID: runtime.provider.id, force: true) }
        }
    }
}
