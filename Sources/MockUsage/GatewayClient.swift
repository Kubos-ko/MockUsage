import Foundation

struct GatewayClaim {
    let origin: String
    let identity: ExportIdentity
    let device: String
    let check: String
    let expires: Date
    fileprivate let claim: String
}

final class ExportTransport: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    static func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 20
        let session = URLSession(configuration: config, delegate: ExportTransport(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, result) = try await session.bytes(for: request)
        guard let http = result as? HTTPURLResponse, http.url == request.url else { throw ExportError.response }
        guard http.statusCode == 200 else { return (Data(), http) }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 16_384 else { throw ExportError.response }
            data.append(byte)
        }
        return (data, http)
    }
}

struct GatewayClient {
    var send: (URLRequest) async throws -> (Data, HTTPURLResponse) = ExportTransport.send

    static func origin(_ input: String) throws -> String {
        let raw = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.count <= 300,
              raw.range(of: #"\Ahttps://(?:[A-Za-z0-9.-]+|\[[0-9A-Fa-f:]+\])(?::[0-9]{1,5})?/?\z"#,
                        options: .regularExpression) != nil,
              let url = URL(string: raw), let host = url.host, !host.isEmpty,
              (1...65535).contains(url.port ?? 443) else { throw ExportError.origin }
        return raw.hasSuffix("/") ? String(raw.dropLast()) : raw
    }

    private static func parseDate(_ text: String) -> Date? {
        let iso = ISO8601DateFormatter()
        if let date = iso.date(from: text) { return date }
        iso.formatOptions.insert(.withFractionalSeconds)
        return iso.date(from: text)
    }

    private static func nextAttempt(_ header: String?) -> Date {
        let now = Date()
        if let header, let seconds = Int(header), (0...31_622_400).contains(seconds) {
            return now.addingTimeInterval(Double(seconds))
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        if let header, let date = formatter.date(from: header), date > now { return date }
        return now.addingTimeInterval(300)
    }

    private func post<Input: Encodable, Output: Decodable>(_ path: String, origin: String,
                            token: String? = nil, body: Input) async throws -> Output {
        let host = try Self.origin(origin)
        guard let url = URL(string: host + "/gateway/v1/telemetry/" + path) else { throw ExportError.origin }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        request.httpBody = try encoder.encode(body)
        let data: Data, response: HTTPURLResponse
        do {
            try Task.checkCancellation()
            (data, response) = try await send(request)
        } catch let error as ExportError { throw error }
        catch { throw ExportError.offline }
        switch response.statusCode {
        case 200:
            guard let result = try? JSONDecoder().decode(Output.self, from: data) else { throw ExportError.response }
            return result
        case 401, 403: throw ExportError.access
        case 409: throw path == "pairing/exchange" ? ExportError.pending : ExportError.account
        case 429: throw ExportError.limited(Self.nextAttempt(response.value(forHTTPHeaderField: "Retry-After")))
        default: throw ExportError.response
        }
    }

    func begin(origin input: String, code: String, identity: ExportIdentity) async throws -> GatewayClaim {
        struct ClaimResponse: Decodable { let device, provider, check, claim, expires_at: String }
        let origin = try Self.origin(input)
        guard code.range(of: #"\A[A-Z0-9]{16}\z"#, options: .regularExpression) != nil else { throw ExportError.code }
        let result: ClaimResponse = try await post("pairing/claim", origin: origin, body: ["code": code])
        guard result.provider == identity.provider,
              result.claim.range(of: #"\Amg_pair_[A-Za-z0-9_-]{43}\z"#, options: .regularExpression) != nil,
              result.check.range(of: #"\A[0-9]{8}\z"#, options: .regularExpression) != nil,
              (1...100).contains(result.device.count),
              let expiry = Self.parseDate(result.expires_at), expiry.timeIntervalSinceNow > 0,
              expiry.timeIntervalSinceNow <= 360 else { throw ExportError.pairing }
        return GatewayClaim(origin: origin, identity: identity, device: result.device, check: result.check,
                            expires: expiry, claim: result.claim)
    }

    func exchange(_ pending: GatewayClaim) async throws -> ExportBinding {
        struct Grant: Decodable { let id: UUID; let token: String }
        guard pending.expires > Date() else { throw ExportError.expired }
        let grant: Grant = try await post("pairing/exchange", origin: pending.origin, token: pending.claim,
                                          body: [String: String]())
        guard ExportBinding.validToken(grant.token)
        else { throw ExportError.response }
        return ExportBinding(origin: pending.origin, identity: pending.identity, token: grant.token)
    }

    func upload(_ reading: ExportReading, binding: ExportBinding) async throws {
        struct Receipt: Decodable { let imported, duplicates: Int }
        guard ExportBinding.validToken(binding.token) else { throw ExportError.access }
        guard reading.account_ref == binding.identity.account else { throw ExportError.account }
        let result: Receipt = try await post("plan-snapshots", origin: binding.origin, token: binding.token,
                                             body: ["snapshots": [reading]])
        guard (result.imported == 1 && result.duplicates == 0) || (result.imported == 0 && result.duplicates == 1)
        else { throw ExportError.response }
    }
}
