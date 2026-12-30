import Foundation
import CryptoKit
import Security
#if SWIFT_PACKAGE
import UsageCore
#endif

enum ExportError: Error, Equatable {
    case origin, code, pairing, expired, pending, access, account, storage, offline, response, invalidReading
    case exchangeUncertain, revokeDevice
    case limited(Date)

    var message: String {
        switch self {
        case .origin: return "Enter the telemetry HTTPS origin, without a path, query or credentials."
        case .code: return "Enter the 16-character pairing code from the gateway."
        case .pairing: return "Check the provider and start a fresh pairing in the gateway."
        case .expired: return "Pairing expired. Start a new pairing in the gateway."
        case .pending: return "Approve the device in the gateway and confirm again. Check for a duplicate device name."
        case .access: return "Gateway access denied. Check the pairing or reconnect the source."
        case .account: return "Source or account changed. Disconnect and pair the intended account."
        case .exchangeUncertain: return "Pairing could not be confirmed. Check Telemetry and revoke this device if listed before starting over."
        case .revokeDevice: return "The gateway issued a device token that could not be saved. Revoke this device in Telemetry before pairing again."
        case .storage: return "Check Keychain access and local storage. Revoke any unused device in the gateway."
        case .offline: return "Gateway unavailable. Check the server and its TLS certificate."
        case .response: return "Unexpected gateway response. Check the server before pairing or sending again."
        case .invalidReading: return "Refresh this source to obtain a verified account reading."
        case .limited(let until): return "Gateway rate limit. Next upload no earlier than \(until.formatted())."
        }
    }
}

private func digest(_ text: String) -> String {
    SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
}

struct ExportIdentity: Codable, Equatable {
    let sourceID: UUID
    let provider: String
    let account: String
    let connection: String

    init(source: Source, configuration: Configuration, reading: UsageSnapshot, now: Date) throws {
        guard configuration.sources.contains(source), source.enabled, source.isValid, reading.provider == source.provider,
              reading.runtime?.status == .verified, reading.runtime?.protocolVersion == 1,
              let account = reading.accountKey, account.range(of: #"\A[a-f0-9]{64}\z"#, options: .regularExpression) != nil,
              (-60...900).contains(now.timeIntervalSince(reading.capturedDate)) else { throw ExportError.invalidReading }
        sourceID = source.id
        provider = source.provider == .claude ? "anthropic" : "openai"
        self.account = account
        connection = digest([configuration.dockerPath, configuration.dockerContext, source.container].joined(separator: "\0"))
    }
}

// Build the transport document explicitly. Encoding UsageSnapshot directly would
// expose reset IDs, descriptions, model labels and collector diagnostics.
struct ExportReading: Encodable {
    struct Window: Encodable {
        let bucket: String
        let scope: String
        let percent: Double
        let duration_seconds: Int?
        let resets_at: Date?

        init?(_ window: UsageWindow) {
            guard (0...100).contains(window.usedPercent) else { return nil }
            let duration = window.durationSeconds.flatMap(Int.init(exactly:))
            duration_seconds = duration.flatMap { (1...31_622_400).contains($0) ? $0 : nil }
            if duration == 18_000 || window.id == "five_hour" { bucket = "session" }
            else if duration == 604_800 || window.id.hasPrefix("seven_day") || window.id.hasPrefix("scoped-") { bucket = "weekly" }
            else if window.id.hasSuffix("primary_window") { bucket = "primary" }
            else if window.id.hasSuffix("secondary_window") { bucket = "secondary" }
            else { return nil }
            switch window.scope.lowercased() {
            case "all models": scope = "all"
            case "sonnet", "opus", "cowork", "haiku", "fable": scope = window.scope.lowercased()
            default: scope = "model-" + digest(window.scope).prefix(12)
            }
            percent = window.usedPercent
            resets_at = window.resetsAt.flatMap(ExportReading.date)
        }
    }

    struct Offer: Encodable {
        let kind: String
        let amount: Double
        let expires_at: Date?
    }

    let event_id = UUID()
    let observed_at: Date
    let account_ref: String
    let adapter = "mockusage"
    #if SWIFT_PACKAGE
    let version = "0.13.0"
    #else
    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
    #endif
    let windows: [Window]
    let offers: [Offer]

    private static func date(_ seconds: Double) -> Date? {
        guard (0...253_402_300_799).contains(seconds) else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    init(_ snapshot: UsageSnapshot, identity: ExportIdentity) throws {
        guard snapshot.accountKey == identity.account,
              let observed = Self.date(snapshot.capturedAt) else { throw ExportError.invalidReading }
        account_ref = identity.account
        observed_at = observed
        var seen = Set<String>()
        windows = snapshot.windows.compactMap(Window.init).filter {
            seen.insert("\($0.bucket):\($0.scope)").inserted
        }
        var values: [Offer] = []
        if let extra = snapshot.extra, let balance = extra.balance, (0...1_000_000_000_000).contains(balance),
           ["credits", "USD"].contains(extra.unit) {
            values.append(Offer(kind: extra.unit == "credits" ? "credits" : "extra_usd", amount: balance, expires_at: nil))
        }
        if snapshot.resets.state == "available" {
            let grants = snapshot.resets.items.filter { $0.isCurrent(at: observed) }
            let amount = grants.reduce(0.0) { $0 + Double($1.count) }
            let expiries = grants.compactMap { $0.expiresAt.flatMap(Self.date) }
            if expiries.count == grants.count, let expiry = expiries.min(), (1...1_000_000_000_000).contains(amount) {
                values.append(Offer(kind: "reset", amount: amount, expires_at: expiry))
            }
        }
        for offer in snapshot.offers where values.count < 16 {
            guard let kind = offer.kind, ["cloud_usd", "allowance_percent"].contains(kind),
                  let amount = offer.amount, (0...(kind == "allowance_percent" ? 100 : 1_000_000_000_000)).contains(amount)
            else { continue }
            values.append(Offer(kind: kind, amount: amount, expires_at: offer.expiresAt.flatMap(Self.date)))
        }
        offers = values
        guard windows.count <= 64, !windows.isEmpty || !offers.isEmpty else { throw ExportError.invalidReading }
    }
}

struct ExportBinding: Codable {
    let origin: String
    let identity: ExportIdentity
    let token: String

    static func validToken(_ token: String) -> Bool {
        token.range(of: #"\Amg_tel_[A-Za-z0-9_-]{43}\z"#, options: .regularExpression) != nil
    }
}

// Only the opaque keychain item handle is persisted in the source configuration.
protocol ExportVault {
    func add(_ binding: ExportBinding, id: UUID) throws
    func load(_ id: UUID) throws -> ExportBinding
    func remove(_ id: UUID) throws
}

struct ExportKeychain: ExportVault {
    private func query(_ id: UUID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "local.mockusage.app.telemetry",
         kSecAttrAccount as String: id.uuidString,
         kSecAttrSynchronizable as String: false]
    }

    func add(_ binding: ExportBinding, id: UUID) throws {
        var attrs = query(id)
        attrs[kSecValueData as String] = try JSONEncoder().encode(binding)
        guard SecItemAdd(attrs as CFDictionary, nil) == errSecSuccess else { throw ExportError.storage }
    }

    func load(_ id: UUID) throws -> ExportBinding {
        var attrs = query(id)
        attrs[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(attrs as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let binding = try? JSONDecoder().decode(ExportBinding.self, from: data)
        else { throw ExportError.storage }
        return binding
    }

    func remove(_ id: UUID) throws {
        let status = SecItemDelete(query(id) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw ExportError.storage }
    }
}
