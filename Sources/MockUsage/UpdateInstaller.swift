import AppKit
import Darwin
import WidgetKit

/// Staging next to the installation keeps the two bundles on the same volume.
/// No operation in the installer touches Application Support or a widget container.
struct UpdateInstaller {
    let installed: URL
    let staging: URL
    var replacement: URL { staging.appendingPathComponent("MockUsage.app") }
    private static let plugin = "Contents/PlugIns/MockUsageWidget.appex"

    static func prepare(_ release: UpdateRelease, installed: URL, publicKey: Data) async throws -> Self {
        let parent = installed.deletingLastPathComponent()
        let files = FileManager.default
        guard installed.pathExtension == "app", files.isWritableFile(atPath: parent.path),
              try installed.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false,
              let current = try? plist(installed), current["CFBundleIdentifier"] as? String == "local.mockusage.app",
              let version = AppVersion(current["CFBundleShortVersionString"] as? String ?? ""),
              version < release.version else { throw UpdateFailure.location }
        let archive = try await release.download(publicKey: publicKey)
        let staging = parent.appendingPathComponent(".mockusage-\(UUID().uuidString)", isDirectory: true)
        do {
            try files.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        } catch { throw UpdateFailure.location }
        let update = Self(installed: installed, staging: staging)
        do {
            let zip = staging.appendingPathComponent(release.filename)
            try archive.write(to: zip, options: .withoutOverwriting)
            try run("/usr/bin/ditto", ["-x", "-k", zip.path, staging.path])
            try validate(update.replacement, version: release.version, publicKey: publicKey)
            return update
        } catch {
            try? files.removeItem(at: staging)
            throw UpdateFailure.damaged
        }
    }

    private static func plist(_ app: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        guard let result = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw UpdateFailure.damaged
        }
        return result
    }

    static func validate(_ app: URL, version: AppVersion, publicKey: Data) throws {
        let widget = app.appendingPathComponent(plugin)
        let host = try plist(app)
        guard let build = host["CFBundleVersion"] as? String, !build.isEmpty,
              host["MockUsageUpdatePublicKey"] as? String == publicKey.base64EncodedString() else {
            throw UpdateFailure.damaged
        }
        for (bundle, id, executable) in [(app, "local.mockusage.app", "MockUsage"),
                                         (widget, "local.mockusage.app.widget", "MockUsageWidget")] {
            let info = try plist(bundle)
            guard info["CFBundleIdentifier"] as? String == id,
                  info["CFBundleExecutable"] as? String == executable,
                  info["CFBundleShortVersionString"] as? String == version.description,
                  info["CFBundleVersion"] as? String == build else { throw UpdateFailure.damaged }
            let binary = bundle.appendingPathComponent("Contents/MacOS/\(executable)")
            for arch in ["arm64", "x86_64"] {
                try run("/usr/bin/lipo", [binary.path, "-verify_arch", arch])
            }
        }
        try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
    }

    private static func run(_ path: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw UpdateFailure.damaged }
    }

    // RENAME_SWAP is atomic. Until launch succeeds, the previous app occupies
    // the staged path and can be put back with exactly the same operation.
    @MainActor
    func install(launch: (URL) async throws -> Void) async throws {
        let files = FileManager.default
        guard renamex_np(installed.path, replacement.path, UInt32(RENAME_SWAP)) == 0 else {
            try? files.removeItem(at: staging)
            throw UpdateFailure.location
        }
        do {
            try await launch(installed)
        } catch {
            guard renamex_np(installed.path, replacement.path, UInt32(RENAME_SWAP)) == 0 else {
                throw UpdateFailure.recovery(replacement)
            }
            try? files.removeItem(at: staging)
            throw UpdateFailure.launch
        }
        try? files.removeItem(at: staging)
    }

    @MainActor
    static func launch(_ app: URL) async throws {
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.arguments = ["--mockusage-updated"]
        let running = try await NSWorkspace.shared.openApplication(at: app, configuration: config)
        guard running.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              running.bundleURL?.resolvingSymlinksInPath().path == app.resolvingSymlinksInPath().path else {
            throw UpdateFailure.launch
        }
        for _ in 0..<100 {
            if running.isTerminated { throw UpdateFailure.launch }
            if running.isFinishedLaunching { return }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        running.terminate()
        throw UpdateFailure.launch
    }

    @MainActor
    static func refreshWidgetAfterLaunch() {
        let pluginURL = Bundle.main.bundleURL.appendingPathComponent(plugin)
        guard FileManager.default.fileExists(atPath: pluginURL.path) else { return }
        let oldWidgets = NSRunningApplication.runningApplications(withBundleIdentifier: "local.mockusage.app.widget")
        try? run("/usr/bin/pluginkit", ["-a", pluginURL.path])
        for widget in oldWidgets where widget.bundleURL?.path == pluginURL.path { widget.terminate() }
        WidgetCenter.shared.reloadTimelines(ofKind: "MockUsageWidget")
    }
}
