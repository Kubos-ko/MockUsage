import Foundation
import CryptoKit

struct AppVersion: Comparable, CustomStringConvertible {
    private let parts: [Int]
    var description: String { parts.map(String.init).joined(separator: ".") }

    init?(_ value: String) {
        let numbers = value.split(separator: ".", omittingEmptySubsequences: false).compactMap { Int($0) }
        guard numbers.count == 3, numbers.allSatisfy({ $0 >= 0 }),
              numbers.map(String.init).joined(separator: ".") == value else { return nil }
        parts = numbers
    }

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.parts.lexicographicallyPrecedes(rhs.parts) }
}

enum UpdateFailure: LocalizedError {
    case unavailable, incomplete, untrusted, location, damaged, launch, recovery(URL)

    var errorDescription: String? {
        switch self {
        case .unavailable: return "Could not check GitHub. Try again later."
        case .incomplete: return "A complete signed update is not available yet. Check again later."
        case .untrusted: return "The download failed signature or checksum verification. Nothing was installed."
        case .location: return "Move Mock Usage to a writable Applications folder and try again."
        case .damaged: return "The new app or widget failed validation. Nothing was installed."
        case .launch: return "The new app could not start. The previous version was restored."
        case .recovery(let path): return "Could not restore automatically. The previous app is at \(path.path)."
        }
    }
}

struct UpdateRelease: Equatable {
    static let repository = "Kubos-ko/MockUsage"
    static let releasesURL = URL(string: "https://github.com/\(repository)/releases")!
    let version: AppVersion
    let size: Int
    var filename: String { "MockUsage-\(version)-macos-universal.zip" }
    var notesURL: URL { Self.releasesURL.appendingPathComponent("tag/v\(version)") }

    private struct Response: Decodable {
        let tag_name: String
        let draft, prerelease: Bool
        let assets: [Asset]
        struct Asset: Decodable {
            let name: String
            let size: Int
        }
    }

    static func parse(_ data: Data, current: AppVersion) throws -> Self? {
        guard let release = try? JSONDecoder().decode(Response.self, from: data),
              !release.draft, !release.prerelease, release.tag_name.hasPrefix("v"),
              let version = AppVersion(String(release.tag_name.dropFirst())) else { throw UpdateFailure.unavailable }
        guard version > current else { return nil }
        let name = "MockUsage-\(version)-macos-universal.zip"
        func size(_ suffix: String) -> Int {
            let matches = release.assets.filter { $0.name == name + suffix }
            return matches.count == 1 ? matches[0].size : 0
        }
        guard (1...67_108_864).contains(size("")), (1...512).contains(size(".sha256")),
              size(".sig") == 64 else { throw UpdateFailure.incomplete }
        return Self(version: version, size: size(""))
    }

    static func latest(current: AppVersion) async throws -> Self? {
        let url = URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!
        return try parse(await fetch(url, limit: 1_000_000), current: current)
    }

    // Only the canonical tag and filename determine download URLs. Release text
    // and server-supplied asset URLs are never interpreted as install instructions.
    func download(publicKey: Data) async throws -> Data {
        let base = Self.releasesURL.appendingPathComponent("download/v\(version)")
        async let signature = Self.fetch(base.appendingPathComponent(filename + ".sig"), limit: 64)
        async let checksum = Self.fetch(base.appendingPathComponent(filename + ".sha256"), limit: 512)
        let archive = try await Self.fetch(base.appendingPathComponent(filename), limit: size)
        try await verify(archive: archive, checksum: checksum, signature: signature, publicKey: publicKey)
        return archive
    }

    func verify(archive: Data, checksum: Data, signature: Data, publicKey: Data) throws {
        let digest = SHA256.hash(data: archive).map { String(format: "%02x", $0) }.joined()
        guard archive.count == size, signature.count == 64,
              String(data: checksum, encoding: .utf8)?.trimmingCharacters(in: .newlines) == "\(digest)  \(filename)",
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey),
              key.isValidSignature(signature, for: archive) else { throw UpdateFailure.untrusted }
    }

    private static func fetch(_ url: URL, limit: Int) async throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 25
        config.timeoutIntervalForResource = 120
        let session = URLSession(configuration: config, delegate: GitHubRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.setValue("MockUsage", forHTTPHeaderField: "User-Agent")
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url?.scheme == "https", http.expectedContentLength <= limit else { throw UpdateFailure.unavailable }
        var data = Data()
        data.reserveCapacity(min(limit, 4_194_304))
        for try await byte in bytes {
            guard data.count < limit else { throw UpdateFailure.incomplete }
            data.append(byte)
        }
        return data
    }
}

private final class GitHubRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        let hosts = ["github.com", "api.github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com"]
        guard let url = request.url, url.scheme == "https", hosts.contains(url.host ?? ""),
              url.user == nil, url.password == nil, url.port == nil || url.port == 443 else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}
