import AppKit
import Combine
import SwiftUI
import UserNotifications
import WidgetKit
#if SWIFT_PACKAGE
import UsageCore
#endif

struct SourceState {
    var widgetIssue: WidgetIssue?
    var runtime: ProviderRuntime?
    var snapshot: UsageSnapshot?
    var error: String?
    var refreshID: UUID?
    var isLoading: Bool { refreshID != nil }
    var isLive = false
    var failures = 0
    var nextRefresh: Date?
    var retryNotBefore: Date?
    var lastAttempt: Date?
}

struct AccountGroup: Identifiable {
    var id: String
    var sources: [Source]
    var state: SourceState
    var name: String { sources.first?.name ?? "Account" }
    var provider: Provider { sources.first?.provider ?? .gptmock }
}

@MainActor
final class UsageStore: ObservableObject {
    static let shared = UsageStore()
    @Published var modelCatalogs: [UUID: ModelCatalogRecord] = [:]
    @Published var checkingModels: Set<UUID> = []
    @Published var resetInProgress = false
    @Published var updateInProgress = false
    @Published var resetResult: String?
    @Published var configuration: Configuration
    @Published var states: [UUID: SourceState] = [:]
    @Published var storageError: String?
    @Published private(set) var exportStatus: [UUID: String] = [:]
    private var pairingRequests = Set<UUID>()
    private let gateway: GatewayClient
    private let vault: ExportVault
    private var uploads: [UUID: Task<Void, Never>] = [:]
    private var limitedUntil: [UUID: Date] = [:]
    private var timer: Timer?
    private var sessionEvents: AnyCancellable?
    private let widgetURL: URL?
    private let reloadWidget: () -> Void
    private var widgetReload: Task<Void, Never>?
    #if WIDGET_SUPPORT
    private var lastRegistrationCheck = Date.distantPast
    #endif
    private var notified: Set<String> = []
    private let directory: URL

    init(directory: URL? = nil, widgetURL: URL? = nil,
         gateway: GatewayClient = GatewayClient(), vault: ExportVault = ExportKeychain(),
         reloadWidget: @escaping () -> Void = {
        WidgetCenter.shared.reloadTimelines(ofKind: "MockUsageWidget")
    }) {
        #if WIDGET_SUPPORT
        self.widgetURL = widgetURL ?? WidgetSnapshotFile.url
        #else
        self.widgetURL = widgetURL
        #endif
        self.reloadWidget = reloadWidget
        self.gateway = gateway
        self.vault = vault
        self.directory = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MockUsage", isDirectory: true)
        let configURL = self.directory.appendingPathComponent("configuration.json")
        if let data = try? Data(contentsOf: configURL), let saved = try? JSONDecoder().decode(Configuration.self, from: data) {
            configuration = saved
        } else {
            configuration = Configuration()
            if !FileManager.default.isExecutableFile(atPath: configuration.dockerPath) {
                for path in ["/opt/homebrew/bin/docker", "/Applications/Docker.app/Contents/Resources/bin/docker"]
                    where FileManager.default.isExecutableFile(atPath: path) {
                    configuration.dockerPath = path; break
                }
            }
        }
        if let data = try? Data(contentsOf: self.directory.appendingPathComponent("usage-cache.json")),
           let cache = try? JSONDecoder().decode([String: UsageSnapshot].self, from: data) {
            for source in configuration.sources {
                if let snapshot = cache[source.id.uuidString] {
                    states[source.id] = SourceState(snapshot: snapshot.withoutLiveResets(), error: "Cached reading · refresh pending")
                }
            }
        }
        if let data = try? Data(contentsOf: self.directory.appendingPathComponent("model-catalogs.json")),
           let saved = try? JSONDecoder().decode([UUID: ModelCatalogRecord].self, from: data) {
            modelCatalogs = saved.filter { id, record in
                configuration.sources.contains { $0.id == id && record.connectionKey == modelConnectionKey($0) }
            }
        }

    }

    var accounts: [AccountGroup] {
        var result: [AccountGroup] = []
        for source in configuration.sources where source.enabled {
            let state = states[source.id] ?? SourceState()
            let key = UsagePolicy.groupKey(source: source, snapshot: state.snapshot)
            if let index = result.firstIndex(where: { $0.id == key }) {
                result[index].sources.append(source)
                let old = result[index].state
                if (state.isLive && !old.isLive) || (state.isLive == old.isLive &&
                    (state.snapshot?.capturedAt ?? 0) > (old.snapshot?.capturedAt ?? 0)) {
                    result[index].state = state
                }
            } else { result.append(AccountGroup(id: key, sources: [source], state: state)) }
        }
        return result
    }

    func menuAccounts(limit: Int? = nil) -> [AccountGroup] {
        let ids = DisplaySelection.identifiers(available: accounts.map(\.id), selected: configuration.menuAccountIDs,
            limit: min(configuration.menuMaximum, limit ?? DisplaySelection.menuMaximum))
        return ids.compactMap { id in accounts.first { $0.id == id } }
    }

    var menuTitle: String { menuTitle(for: menuAccounts()) }

    func menuTitle(for selected: [AccountGroup]) -> String {

        selected.map { account in
            let letter = account.provider == .gptmock ? "G" : "C"
            guard let snapshot = account.state.snapshot, let value = snapshot.mostUsed else { return "\(letter) —" }
            let stale = !account.state.isLive || Date().timeIntervalSince(snapshot.capturedDate) > 900
            return "\(letter) \(Int(value.rounded()))%\(stale ? "·" : "")"
        }.joined(separator: "  ")
    }

    var colorScheme: ColorScheme? {
        configuration.appearance == "dark" ? .dark : configuration.appearance == "light" ? .light : nil
    }

    func changeZoom(_ delta: Double) {
        configuration.zoom = min(1.6, max(0.8, (configuration.zoom * 10 + delta * 10).rounded() / 10))
        saveConfiguration()
    }
    func resetZoom() { configuration.zoom = 1; saveConfiguration() }

    func start() {
        guard timer == nil else { return }
        #if WIDGET_SUPPORT
        checkWidgetRegistration()
        #endif
        timer = Timer(timeInterval: 15, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.refreshDue() }
        }
        if let timer { RunLoop.main.add(timer, forMode: .common) }
        observeSessionChanges(workspace: NSWorkspace.shared.notificationCenter,
                              screens: DistributedNotificationCenter.default())
        Task { await refreshAll() }
    }

    func observeSessionChanges(workspace: NotificationCenter, screens: NotificationCenter) {
        // A screen can unlock without system sleep. Treat distributed events only
        // as refresh hints. Ignore their payload and keep all normal polling guards.
        sessionEvents = Publishers.Merge3(
            workspace.publisher(for: NSWorkspace.didWakeNotification),
            workspace.publisher(for: NSWorkspace.sessionDidBecomeActiveNotification),
            screens.publisher(for: Notification.Name("com.apple.screenIsUnlocked"))
        )
        .debounce(for: .seconds(1), scheduler: DispatchQueue.main)
        .sink { [weak self] _ in
            Task { @MainActor in await self?.resumeSession() }
        }
    }

    func resumeSession() async {
        #if WIDGET_SUPPORT
        checkWidgetRegistration()
        #endif
        // WidgetKit can defer a reload while the screen is locked, even if the
        // host successfully wrote the same data it will publish on unlock.
        publishWidget(forceReload: true)
        guard configuration.refreshAfterWake else { return }
        await withTaskGroup(of: Void.self) { group in
            for source in configuration.sources where source.enabled && effectiveInterval(source) > 0 {
                group.addTask { await self.refresh(source) }
            }
        }
    }

    func refreshDue() async {
        #if WIDGET_SUPPORT
        checkWidgetRegistration()
        #endif
        await withTaskGroup(of: Void.self) { group in
            for source in configuration.sources where source.enabled {
                let state = states[source.id] ?? SourceState()
                guard effectiveInterval(source) > 0, !state.isLoading,
                      state.nextRefresh.map({ $0 <= Date() }) ?? true else { continue }
                group.addTask { await self.refresh(source) }
            }
        }
        await checkInitialModelCatalogs()
    }

    func refreshAll() async {
        await withTaskGroup(of: Void.self) { group in
            for source in configuration.sources where source.enabled {
                group.addTask { await self.refresh(source) }
            }
        }
        await checkInitialModelCatalogs()
    }

    private func modelConnectionKey(_ source: Source) -> String {
        [configuration.dockerPath, configuration.dockerContext, source.container, source.provider.rawValue].joined(separator: "|")
    }

    private func persistModelCatalogs() {
        do { try write(modelCatalogs, name: "model-catalogs.json") }
        catch { storageError = "Could not save the model catalog cache." }
    }

    private func checkInitialModelCatalogs() async {
        await withTaskGroup(of: Void.self) { group in
            for source in configuration.sources where source.enabled {
                group.addTask { await self.refreshModels(source) }
            }
        }
    }

    func refreshModels(_ source: Source, force: Bool = false) async {
        guard source.enabled, !resetInProgress, !checkingModels.contains(source.id),
              !(states[source.id]?.isLoading ?? false) else { return }
        let connection = modelConnectionKey(source)
        let previous = modelCatalogs[source.id].flatMap { $0.connectionKey == connection ? $0 : nil }
        if !force && !ModelCatalogRecord.needsInitialCheck(previous, connectionKey: connection) { return }
        if let previous {
            if force && Date().timeIntervalSince1970 - previous.attemptedAt < 60 { return }
        }
        checkingModels.insert(source.id)
        defer { checkingModels.remove(source.id) }
        let config = configuration
        let attemptedAt = Date().timeIntervalSince1970
        var record = ModelCatalogRecord(connectionKey: connection, attemptedAt: attemptedAt,
                                        catalog: previous?.catalog, error: nil)
        // Persist the attempt before I/O so restarts do not silently retry a failed check.
        record.error = "Model check did not complete. Check models in Sources to retry."
        modelCatalogs[source.id] = record
        persistModelCatalogs()
        record.error = nil
        let checkedRuntime = states[source.id]?.snapshot?.runtime?.providerVersion
        do {
            let response = try await DockerBridge.models(source: source, configuration: config)
            if let catalog = response.catalog {
                if let activeKey = states[source.id]?.snapshot?.accountKey, activeKey != catalog.accountKey {
                    record.catalog = nil
                    record.error = "Account changed during the check. Refresh usage and check models again."
                } else { record.catalog = catalog }
            } else {
                record.error = "Model check unavailable (\(response.error ?? "invalid_response"))."
                if [.signIn, .denied].contains(WidgetIssue.forCollector(response.error)) { record.catalog = nil }
            }
        } catch { record.error = "Model check failed. Last successful catalog may be outdated." }
        guard configuration.sources.contains(source), modelConnectionKey(source) == connection else { return }
        if states[source.id]?.snapshot?.runtime?.providerVersion != checkedRuntime {
            record.invalidate(accountChanged: false, runtimeChanged: true)
        }
        modelCatalogs[source.id] = record
        persistModelCatalogs()
    }

    func effectiveInterval(_ source: Source) -> Int { source.interval < 0 ? configuration.interval : source.interval }

    func refresh(_ source: Source) async {
        // A claim or exchange consumes a single-use proof. Keep its verified
        // reading stable. A skipped due check stays due for the next timer tick.
        guard !pairingRequests.contains(source.id), !resetInProgress, !(states[source.id]?.isLoading ?? false),
              source.enabled, configuration.sources.contains(source) else { return }
        // Provider Retry-After applies to automatic and manual refresh alike.
        if let deadline = states[source.id]?.retryNotBefore, deadline > Date() { return }
        // Manual clicks also respect a short cooldown; never create overlapping probes.
        if let last = states[source.id]?.lastAttempt, Date().timeIntervalSince(last) < 20 { return }
        let capturedConfig = configuration
        let refreshID = UUID()
        states[source.id, default: SourceState()].lastAttempt = Date()
        states[source.id]?.refreshID = refreshID
        let result: Result<CollectorResponse, Error>
        do { result = .success(try await DockerBridge.collect(source: source, configuration: capturedConfig)) }
        catch { result = .failure(error) }
        // An edit can invalidate a read or start a replacement before the first read finishes.
        // Release only this request's slot, even if its result must be discarded.
        guard states[source.id]?.refreshID == refreshID else { return }
        states[source.id]?.refreshID = nil
        guard configuration.sources.contains(source), configuration.dockerContext == capturedConfig.dockerContext,
              configuration.dockerPath == capturedConfig.dockerPath else { return }
        switch result {
        case .success(let response):
            let detectedRuntime = response.snapshot?.runtime ?? response.runtime
            let oldRuntime = states[source.id]?.runtime ?? states[source.id]?.snapshot?.runtime
            if let detectedRuntime {
                if oldRuntime?.providerVersion != detectedRuntime.providerVersion || oldRuntime?.adapterID != detectedRuntime.adapterID {
                    modelCatalogs[source.id]?.invalidate(accountChanged: false, runtimeChanged: true)
                    persistModelCatalogs()
                }
                states[source.id, default: SourceState()].runtime = detectedRuntime
            }
            if let snapshot = response.snapshot {
                let previousSnapshot = states[source.id]?.snapshot
                let accountChanged = (modelCatalogs[source.id]?.catalog.map { $0.accountKey != snapshot.accountKey } ?? false)
                    || (previousSnapshot.map { $0.accountKey != snapshot.accountKey } ?? false)
                let runtimeChanged = previousSnapshot.map { $0.runtime?.providerVersion != snapshot.runtime?.providerVersion } ?? false
                if accountChanged || runtimeChanged {
                    modelCatalogs[source.id]?.invalidate(accountChanged: accountChanged, runtimeChanged: runtimeChanged)
                    persistModelCatalogs()
                }
                states[source.id] = SourceState(runtime: snapshot.runtime, snapshot: snapshot, isLive: true,
                    nextRefresh: effectiveInterval(source) > 0 ? Date().addingTimeInterval(Double(effectiveInterval(source))) : nil,
                    lastAttempt: Date())
                notifyIfNeeded(snapshot, source: source)
                exportFresh(source)
            } else {
                fail(source, message: Self.message(for: response.error), retryAfter: response.retryAfter,
                     issue: .forCollector(response.error))
            }
        case .failure(let error):
            let issue: WidgetIssue
            switch error as? BridgeError {
            case .engineUnavailable: issue = .docker
            case .stopped: issue = .stopped
            case .missingContainer: issue = .missing
            default: issue = .offline
            }
            fail(source, message: error.localizedDescription, retryAfter: nil, issue: issue)
        }
        persistCache()
    }

    func redeem(account: AccountGroup, grant: ResetGrant) async {
        guard !resetInProgress, !updateInProgress else { return }
        guard let snapshot = account.state.snapshot,
              account.state.isLive, snapshot.runtime?.resetSupported == true, Date().timeIntervalSince(snapshot.capturedDate) < 900,
              grant.isCurrent(at: Date()), grant.usableNow == true, grant.canReview == true,
              let source = account.sources.first(where: {
                  configuration.sources.contains($0) && $0.enabled &&
                  states[$0.id]?.isLive == true && states[$0.id]?.isLoading == false &&
                  states[$0.id]?.snapshot?.accountKey == snapshot.accountKey &&
                  states[$0.id]?.runtime?.resetSupported == true &&
                  states[$0.id]?.runtime?.providerVersion == snapshot.runtime?.providerVersion &&
                  states[$0.id]?.runtime?.adapterID == snapshot.runtime?.adapterID &&
                  states[$0.id]?.snapshot?.resets.items.contains(where: { current in
                      current.providerGrantID == grant.providerGrantID && current.confirmationBinding == grant.confirmationBinding &&
                      current.usableNow == true && current.canReview == true && current.isCurrent(at: Date())
                  }) == true
              }) else {
            resetResult = "The account or reset changed. Refresh usage and review it again."
            return
        }
        resetInProgress = true
        let config = configuration
        do {
            let response = try await DockerBridge.redeem(source: source, configuration: config, snapshot: snapshot, grant: grant)
            if let diagnostics = response.diagnostics {
                do { try write(diagnostics, name: "last-reset-diagnostic.json") }
                catch { storageError = "Could not save the sanitized reset diagnostic." }
            }
            switch response.result {
            case "reset": resetResult = "Reset completed. Refreshing account usage."
            case "already_used": resetResult = "This reset has already been used. Refreshing account usage."
            case "not_limited": resetResult = "Nothing to reset. The provider did not apply this reset."
            case "rate_limited": resetResult = "The provider rejected the reset request due to rate limiting. It was not retried. Refresh usage before reviewing it again."
            case "auth_error": resetResult = "The provider rejected reset authorization. Renew the container session and refresh usage."
            case "cooldown": resetResult = "The provider requires a cooldown before this reset can be used."
            case "ineligible", "unavailable": resetResult = "The provider declined this reset. Refresh usage to check its availability."
            case "uncertain": resetResult = "The result could not be confirmed. The request will not be repeated. Check refreshed usage before taking any further action."
            default:
                if let error = response.error, error != "collector_error" {
                    resetResult = error == "http_429"
                        ? "Reset was not sent: the provider still limits the availability check after waiting. Try again later."
                        : "Reset was not sent: \(error). Refresh usage and review the reset again."
                } else {
                    resetResult = "The result could not be confirmed. No automatic retry will occur. Check refreshed usage."
                }
            }
        } catch {
            resetResult = "The result could not be confirmed. No automatic retry will occur. Refresh usage before taking any further action."
        }
        // Remove all cached copies of this account's inventory before reloading.
        for candidate in configuration.sources where states[candidate.id]?.snapshot?.accountKey == snapshot.accountKey {
            states[candidate.id]?.snapshot = states[candidate.id]?.snapshot?.withoutLiveResets()
            states[candidate.id]?.lastAttempt = nil
        }
        resetInProgress = false
        persistCache()
        await refreshAll()
    }

    private func fail(_ source: Source, message: String, retryAfter: Int?, issue: WidgetIssue) {
        guard configuration.sources.contains(source) else { return }
        var state = states[source.id] ?? SourceState()
        state.widgetIssue = issue
        let clear = issue == .signIn || issue == .denied
        if clear { modelCatalogs[source.id]?.catalog = nil; modelCatalogs[source.id]?.error = "Account authentication is unavailable."; persistModelCatalogs() }
        state.failures += 1; state.isLive = false; state.error = message
        state.snapshot = clear ? nil : state.snapshot?.withoutLiveResets()
        state.retryNotBefore = retryAfter.flatMap { $0 > 0 ? Date().addingTimeInterval(Double($0)) : nil }
        state.nextRefresh = effectiveInterval(source) > 0 ? Date().addingTimeInterval(
            UsagePolicy.retryDelay(interval: effectiveInterval(source), failures: state.failures, retryAfter: retryAfter)) : nil
        states[source.id] = state
    }

    static func message(for code: String?) -> String {
        switch code {
        case "login_ended": return "Claude sign-in ended. Run claude auth login inside this container."
        case "renewal_pending": return "Claude could not renew the session. Refresh after five minutes or sign in again inside the container."
        case "http_401", "credentials_expired": return "Sign-in expired. Renew the session in this container, then refresh."
        case "http_403": return "Usage access denied for this account or credential scope."
        case "http_429": return "Provider rate limit reached. Cached data is shown; the next scheduled check will retry."
        case "missing_credentials", "missing_credentials_or_runtime": return "Sign in inside this container and ensure Python 3 is installed."
        case "unsupported_runtime": return "This runtime is not supported by this app. Install an app release with a compatible adapter."
        case "network_error": return "Provider unavailable. Last successful reading is retained."
        default: return "Usage unavailable (\(code ?? "invalid_response")). Check the container session."
        }
    }

    func saveConfiguration() {
        do { try write(configuration, name: "configuration.json"); storageError = nil }
        catch { storageError = "Could not save settings: \(error.localizedDescription)" }
        for source in configuration.sources {
            states[source.id]?.nextRefresh = effectiveInterval(source) > 0
                ? max(Date().addingTimeInterval(Double(max(60, effectiveInterval(source)))), states[source.id]?.retryNotBefore ?? .distantPast)
                : nil
        }
    }

    func saveSource(_ source: Source) {
        guard source.isValid else { return }
        if let index = configuration.sources.firstIndex(where: { $0.id == source.id }) {
            let old = configuration.sources[index]
            if old.container != source.container || old.provider != source.provider {
                disconnectExport(old)
                states[source.id] = nil
                modelCatalogs[source.id] = nil
                persistModelCatalogs()
            } else if !source.enabled {
                uploads.removeValue(forKey: source.id)?.cancel()
            }
            configuration.sources[index] = source
        } else { configuration.sources.append(source) }
        saveConfiguration()
        persistCache()
        Task { await refresh(source); await refreshModels(source) }
    }

    func removeSource(_ source: Source) {
        disconnectExport(source)
        configuration.sources.removeAll { $0.id == source.id }; states[source.id] = nil
        modelCatalogs[source.id] = nil; persistModelCatalogs()
        saveConfiguration(); persistCache()
    }

    func connectionChanged() {
        for source in configuration.sources { disconnectExport(source) }
        states = [:]; modelCatalogs = [:]; persistModelCatalogs(); saveConfiguration(); persistCache()
        Task { await refreshAll() }
    }

    var widgetAccounts: [WidgetAccount] {
        accounts.map { account in
            WidgetAccount(id: account.id, name: account.name, snapshot: account.state.snapshot,
                          isLive: account.state.isLive, issue: account.state.widgetIssue)
        }
    }

    #if WIDGET_SUPPORT
    /// macOS can lose the local ad-hoc extension registration after a system update.
    private func checkWidgetRegistration() {
        guard Date().timeIntervalSince(lastRegistrationCheck) >= 900,
              let plugins = Bundle.main.builtInPlugInsURL else { return }
        lastRegistrationCheck = Date()
        let plugin = plugins.appendingPathComponent("MockUsageWidget.appex")
        guard FileManager.default.fileExists(atPath: plugin.path) else { return }
        Task {
            do {
                let listing = try await DockerBridge.execute(path: "/usr/bin/pluginkit",
                    arguments: ["-m", "-A", "-D", "-v", "-i", WidgetSnapshotFile.extensionIdentifier],
                    input: nil, timeout: 8)
                guard !String(decoding: listing, as: UTF8.self).contains(plugin.path) else { return }
                _ = try await DockerBridge.execute(path: "/usr/bin/pluginkit",
                    arguments: ["-a", plugin.path], input: nil, timeout: 8)
                WidgetCenter.shared.reloadTimelines(ofKind: "MockUsageWidget")
            } catch {
                storageError = "Could not check the desktop widget registration. Reinstall Mock Usage if the widget is missing."
            }
        }
    }
    #endif

    private func persistCache() {
        let values = states.reduce(into: [String: UsageSnapshot]()) { result, entry in
            if let snapshot = entry.value.snapshot { result[entry.key.uuidString] = snapshot.withoutLiveResets() }
        }
        do { try write(values, name: "usage-cache.json") }
        catch { storageError = "Could not save the local usage cache." }
        publishWidget()
    }

    private func publishWidget(forceReload: Bool = false) {
        guard let widgetURL else { return }
        do {
            let changed = try WidgetSnapshotFile.write(widgetAccounts, to: widgetURL)
            guard changed || forceReload else { return }
            // A single poll can complete several source reads within a few milliseconds.
            widgetReload?.cancel()
            widgetReload = Task { [reloadWidget] in
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled else { return }
                reloadWidget()
            }
        } catch { storageError = "The desktop widget snapshot could not be updated." }
    }

    private func write<T: Encodable>(_ value: T, name: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = directory.appendingPathComponent(name)
        try JSONEncoder().encode(value).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    func requestNotifications() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func notifyIfNeeded(_ snapshot: UsageSnapshot, source: Source) {
        guard configuration.notifications else { return }
        for window in snapshot.windows {
            for threshold in [80, 95] where window.usedPercent >= Double(threshold) {
                let key = "\(snapshot.accountKey ?? source.id.uuidString):\(window.id):\(window.resetsAt ?? 0):\(threshold)"
                guard notified.insert(key).inserted else { continue }
                let content = UNMutableNotificationContent()
                content.title = "\(source.name): \(threshold)% used"
                content.body = "\(window.scope) · \(window.title)"
                UNUserNotificationCenter.current().add(.init(identifier: key, content: content, trigger: nil))
            }
        }
    }
}

extension UsageStore {
    func exportIdentity(for source: Source) throws -> ExportIdentity {
        guard let state = states[source.id], state.isLive, !state.isLoading, let snapshot = state.snapshot
        else { throw ExportError.invalidReading }
        return try ExportIdentity(source: source, configuration: configuration, reading: snapshot, now: Date())
    }

    private func checkPairing(_ source: Source, identity: ExportIdentity) throws {
        try Task.checkCancellation()
        guard configuration.exportItems[source.id] == nil, try exportIdentity(for: source) == identity
        else { throw ExportError.account }
    }

    func beginPairing(_ source: Source, origin: String, code: String) async throws -> GatewayClaim {
        let identity = try exportIdentity(for: source)
        try checkPairing(source, identity: identity)
        guard pairingRequests.insert(source.id).inserted else { throw ExportError.invalidReading }
        defer { pairingRequests.remove(source.id) }
        let claim = try await gateway.begin(origin: origin, code: code, identity: identity)
        try checkPairing(source, identity: identity)
        return claim
    }

    func finishPairing(_ claim: GatewayClaim, source: Source) async throws {
        try checkPairing(source, identity: claim.identity)
        guard pairingRequests.insert(source.id).inserted else { throw ExportError.invalidReading }
        defer { pairingRequests.remove(source.id) }
        let binding: ExportBinding
        do {
            binding = try await gateway.exchange(claim)
        } catch ExportError.offline, ExportError.response {
            exportStatus[source.id] = ExportError.exchangeUncertain.message
            throw ExportError.exchangeUncertain
        }
        let item = UUID()
        var next = configuration
        var added = false
        do {
            // The server has consumed the proof. Recheck the account even
            // while scheduled reads are suspended, since settings can change.
            try checkPairing(source, identity: binding.identity)
            try vault.add(binding, id: item)
            added = true
            next.exportItems[source.id] = item
            try write(next, name: "configuration.json")
        } catch {
            if added { try? vault.remove(item) }
            exportStatus[source.id] = ExportError.revokeDevice.message
            throw ExportError.revokeDevice
        }
        configuration = next
        exportStatus[source.id] = "Paired · waiting for the next successful check."
    }

    func disconnectExport(_ source: Source) {
        let id = source.id
        uploads.removeValue(forKey: id)?.cancel()
        limitedUntil[id] = nil
        guard let item = configuration.exportItems.removeValue(forKey: id) else { return }
        exportStatus[id] = "Disconnected locally. Revoke the device in the gateway."
        do { try vault.remove(item) }
        catch { exportStatus[id] = ExportError.storage.message }
        do { try write(configuration, name: "configuration.json") }
        catch { storageError = ExportError.storage.message }
    }

    // Only the successful collector path schedules an export. Never drain cache
    // files or replay a failed request when the gateway comes back online.
    @discardableResult
    func exportFresh(_ source: Source) -> Task<Void, Never>? {
        let id = source.id
        guard let item = configuration.exportItems[id], uploads[id] == nil,
              let snapshot = states[id]?.snapshot else { return nil }
        let upload = Task { [vault, gateway] in
            defer { if !Task.isCancelled { uploads[id] = nil } }
            do {
                try Task.checkCancellation()
                let binding = try await Task.detached { try vault.load(item) }.value
                try Task.checkCancellation()
                guard configuration.exportItems[id] == item,
                      states[id]?.snapshot?.capturedAt == snapshot.capturedAt else { return }
                guard try exportIdentity(for: source) == binding.identity else { throw ExportError.account }
                if let deadline = limitedUntil[id], deadline > Date() { return }
                let reading = try ExportReading(snapshot, identity: binding.identity)
                try await gateway.upload(reading, binding: binding)
                guard !Task.isCancelled, configuration.exportItems[id] == item else { return }
                exportStatus[id] = "Sent \(Date().formatted())"
            } catch {
                guard !Task.isCancelled, configuration.exportItems[id] == item else { return }
                let problem = error as? ExportError ?? .storage
                switch problem {
                case .access, .account:
                    disconnectExport(source)
                    exportStatus[id] = problem.message + " Revoke the old device in the gateway."
                case .limited(let deadline):
                    limitedUntil[id] = deadline
                    exportStatus[id] = problem.message
                default: exportStatus[id] = problem.message
                }
            }
        }
        uploads[id] = upload
        return upload
    }
}
