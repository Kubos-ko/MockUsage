import XCTest
import CryptoKit
import UsageCore
@testable import MockUsage

final class UpdatesTests: XCTestCase {
    private let current = AppVersion("0.11.0")!

    private func fixture(tag: String = "v0.12.0", draft: Bool = false, prerelease: Bool = false,
                         signature: Bool = true, size: Int = 42) throws -> Data {
        let file = "MockUsage-\(tag.dropFirst())-macos-universal.zip"
        var assets: [[String: Any]] = [["name": file, "size": size], ["name": file + ".sha256", "size": 104]]
        if signature { assets.append(["name": file + ".sig", "size": 64]) }
        return try JSONSerialization.data(withJSONObject: [
            "tag_name": tag, "draft": draft, "prerelease": prerelease, "assets": assets
        ])
    }

    func testStableReleaseRequiresCanonicalNewerVersionAndAllAssets() throws {
        for bad in ["1.2", "0.12.0-beta", "01.2.3", "0.12.0/other", "0.-1.0", "999999999999999999999.0.0"] {
            XCTAssertNil(AppVersion(bad))
        }
        let release = try XCTUnwrap(UpdateRelease.parse(fixture(), current: current))
        XCTAssertEqual(release.version.description, "0.12.0")
        XCTAssertEqual(release.notesURL.absoluteString, "https://github.com/Kubos-ko/MockUsage/releases/tag/v0.12.0")
        XCTAssertNil(try UpdateRelease.parse(fixture(tag: "v0.9.9"), current: current))
        XCTAssertNil(try UpdateRelease.parse(fixture(tag: "v0.11.0", signature: false), current: current))
        for bad in try [fixture(draft: true), fixture(prerelease: true), fixture(signature: false),
                        fixture(tag: "v0.12.0-rc"), fixture(size: 100_000_000)] {
            XCTAssertThrowsError(try UpdateRelease.parse(bad, current: current))
        }
    }

    func testTamperedDownloadFailsEvenIfTheChecksumWasReplaced() throws {
        let key = Curve25519.Signing.PrivateKey()
        let bytes = Data("sample".utf8)
        let release = try XCTUnwrap(UpdateRelease.parse(fixture(size: bytes.count), current: current))
        func sum(_ data: Data) -> Data {
            let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            return Data("\(hash)  \(release.filename)\n".utf8)
        }
        let signature = try key.signature(for: bytes)
        let publicKey = key.publicKey.rawRepresentation
        try release.verify(archive: bytes, checksum: sum(bytes), signature: signature, publicKey: publicKey)
        let changed = Data("tamper".utf8)
        XCTAssertThrowsError(try release.verify(archive: changed, checksum: sum(changed), signature: signature, publicKey: publicKey))
        XCTAssertThrowsError(try release.verify(archive: bytes, checksum: sum(changed), signature: signature, publicKey: publicKey))
        XCTAssertThrowsError(try release.verify(archive: bytes, checksum: sum(bytes), signature: Data(), publicKey: publicKey))
        XCTAssertThrowsError(try release.verify(archive: bytes, checksum: sum(bytes), signature: signature,
                                               publicKey: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation))
    }

    @MainActor
    func testDailyChecksPersistAcrossLaunchesAndManualChecksRemainAvailable() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var calls = 0
        let candidate = try UpdateRelease.parse(fixture(), current: current)
        let lookup: (AppVersion) async throws -> UpdateRelease? = { _ in
            calls += 1
            return calls > 1 ? candidate : nil
        }
        let first = AppUpdater(defaults: defaults, version: "0.11.0", lookup: lookup)
        await first.check(background: true)
        await first.check(background: true)
        let second = AppUpdater(defaults: defaults, version: "0.11.0", lookup: lookup)
        await second.check(background: true)
        XCTAssertEqual(calls, 1)
        defaults.set(Date().addingTimeInterval(-86401), forKey: "lastSuccessfulUpdateCheck")
        let third = AppUpdater(defaults: defaults, version: "0.11.0", lookup: lookup)
        await third.check(background: true)
        XCTAssertEqual(third.available, candidate)
        XCTAssertEqual(calls, 2)
        third.automatic = false
        let fourth = AppUpdater(defaults: defaults, version: "0.11.0", lookup: lookup)
        await fourth.check(background: true)
        XCTAssertEqual(calls, 2)
        await fourth.check()
        XCTAssertEqual(calls, 3)
        XCTAssertEqual(fourth.available, candidate)
        XCTAssertFalse(fourth.installing)
    }

    @MainActor
    func testSwapAndRollbackPreserveSettingsAndWidgetSelections() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let installed = root.appendingPathComponent("MockUsage.app")
        let preferences = root.appendingPathComponent("Settings")
        let staging = root.appendingPathComponent(".staging")
        let update = UpdateInstaller(installed: installed, staging: staging)
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        for directory in [installed, preferences, update.replacement] {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let store = UsageStore(directory: preferences)
        let source = Source(name: "Fixture", container: "simulation-only", provider: .claude)
        store.configuration.sources = [source]
        store.configuration.zoom = 1.3
        store.configuration.menuAccountIDs = ["selected"]
        store.saveConfiguration()
        let config = preferences.appendingPathComponent("configuration.json")
        let saved = try Data(contentsOf: config)
        let widget = preferences.appendingPathComponent("widget-usage.json")
        try WidgetSnapshotFile.write(store.widgetAccounts, to: widget)
        let widgetData = try Data(contentsOf: widget)
        try Data("old".utf8).write(to: installed.appendingPathComponent("marker"))
        func stage() throws {
            try fm.createDirectory(at: update.replacement, withIntermediateDirectories: true)
            try Data("new".utf8).write(to: update.replacement.appendingPathComponent("marker"))
        }
        try stage()
        do {
            try await update.install { app in
                XCTAssertEqual(try Data(contentsOf: app.appendingPathComponent("marker")), Data("new".utf8))
                throw UpdateFailure.launch
            }
            XCTFail("Launch failure must abort the install")
        } catch UpdateFailure.launch {}
        XCTAssertEqual(try Data(contentsOf: installed.appendingPathComponent("marker")), Data("old".utf8))
        try stage()
        try await update.install { app in XCTAssertEqual(app, installed) }
        XCTAssertEqual(try Data(contentsOf: installed.appendingPathComponent("marker")), Data("new".utf8))
        XCTAssertFalse(fm.fileExists(atPath: staging.path))
        XCTAssertEqual(try Data(contentsOf: config), saved)
        XCTAssertEqual(try Data(contentsOf: widget), widgetData)
        let restored = UsageStore(directory: preferences)
        XCTAssertEqual(restored.configuration.sources, [source])
        XCTAssertEqual(restored.configuration.menuAccountIDs, ["selected"])
        XCTAssertEqual(restored.configuration.zoom, 1.3)
    }
}
