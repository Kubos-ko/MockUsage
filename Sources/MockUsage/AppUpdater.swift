import AppKit
import Combine

@MainActor
final class AppUpdater: ObservableObject {
    static let shared = AppUpdater()
    private let defaults: UserDefaults
    private let current: AppVersion?
    private let lookup: (AppVersion) async throws -> UpdateRelease?
    private var timer: Timer?
    @Published var automatic: Bool {
        didSet { defaults.set(automatic, forKey: "automaticUpdateChecks") }
    }
    @Published private(set) var lastChecked: Date?
    @Published private(set) var available: UpdateRelease?
    @Published private(set) var error: String?
    @Published private(set) var checking = false
    @Published private(set) var installing = false

    init(defaults: UserDefaults = .standard,
         version: String? = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
         lookup: @escaping (AppVersion) async throws -> UpdateRelease? = UpdateRelease.latest) {
        self.defaults = defaults
        self.current = version.flatMap(AppVersion.init)
        self.lookup = lookup
        automatic = defaults.object(forKey: "automaticUpdateChecks") as? Bool ?? true
        if defaults.string(forKey: "checkedAppVersion") == version {
            lastChecked = defaults.object(forKey: "lastSuccessfulUpdateCheck") as? Date
        }
    }

    func start() {
        guard timer == nil, current != nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.check(background: true) }
        }
        Task { await check(background: true) }
    }

    func check(background: Bool = false) async {
        guard let current, !checking, !installing else { return }
        if background {
            guard automatic else { return }
            if let lastChecked, (0..<86400).contains(Date().timeIntervalSince(lastChecked)) { return }
        }
        checking = true
        defer { checking = false }
        do {
            available = try await lookup(current)
            lastChecked = Date()
            error = nil
            // Recheck on launch if an update was offered. Never trust a saved
            // download URL or an old signature after restarting the application.
            defaults.set(available == nil ? current.description : nil, forKey: "checkedAppVersion")
            defaults.set(lastChecked, forKey: "lastSuccessfulUpdateCheck")
        } catch {
            self.error = (error as? UpdateFailure ?? .unavailable).localizedDescription
        }
    }

    func install(_ release: UpdateRelease, store: UsageStore) async {
        guard release == available, !checking, !installing, !store.resetInProgress,
              let current, release.version > current,
              let encoded = Bundle.main.object(forInfoDictionaryKey: "MockUsageUpdatePublicKey") as? String,
              let key = Data(base64Encoded: encoded) else { return }
        installing = true
        store.updateInProgress = true
        error = nil
        do {
            let update = try await UpdateInstaller.prepare(release, installed: Bundle.main.bundleURL, publicKey: key)
            try await update.install(launch: UpdateInstaller.launch)
            installing = false
            NSApp.terminate(nil)
        } catch {
            installing = false
            store.updateInProgress = false
            self.error = (error as? UpdateFailure)?.localizedDescription ?? "The download failed. Try again later."
        }
    }
}
