import AppKit
import XCTest
import UsageCore
@testable import MockUsage

final class SessionRefreshTests: XCTestCase {
    @MainActor
    func testUnlockRedeliversUnchangedWidgetWithoutPollingWhenDisabled() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("widget.json")
        let reload = expectation(description: "Unlock reloads a previously written snapshot")
        let store = UsageStore(directory: root, widgetURL: url) { reload.fulfill() }
        let source = Source(name: "Fixture", container: "simulation-only", provider: .claude)
        store.configuration.sources = [source]
        store.configuration.refreshAfterWake = false
        store.configuration.dockerPath = root.appendingPathComponent("absent-docker").path
        XCTAssertTrue(try WidgetSnapshotFile.write(store.widgetAccounts, to: url))
        let workspace = NotificationCenter(), screens = NotificationCenter()
        store.observeSessionChanges(workspace: workspace, screens: screens)
        screens.post(name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)
        await fulfillment(of: [reload], timeout: 6)
        XCTAssertFalse(try WidgetSnapshotFile.write(store.widgetAccounts, to: url))
        XCTAssertNil(store.states[source.id]?.lastAttempt)
        XCTAssertNil(store.storageError)
    }

    @MainActor
    func testResumeReadsOnlyEligibleSourcesAndPublishesLiveUsage() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("simulated-docker.py")
        try FileManager.default.copyItem(at: XCTUnwrap(Bundle.module.url(forResource: "simulated-docker", withExtension: "py")), to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        try Data(#"{"version":"2.1.352","status":"verified"}"#.utf8).write(to: root.appendingPathComponent("scenario.json"))
        let url = root.appendingPathComponent("widget.json")
        let reload = expectation(description: "Widget reload requested")
        let store = UsageStore(directory: root, widgetURL: url) { reload.fulfill() }
        let live = Source(name: "Live", container: "simulation-only", provider: .claude)
        let manual = Source(name: "Manual", container: "manual", provider: .claude, interval: 0)
        let paused = Source(name: "Paused", container: "paused", provider: .claude, enabled: false)
        let limited = Source(name: "Limited", container: "limited", provider: .claude)
        store.configuration.sources = [live, manual, paused, limited]
        store.configuration.dockerPath = executable.path
        store.configuration.dockerContext = "offline-simulation"
        store.configuration.refreshAfterWake = true
        store.states[limited.id] = SourceState(retryNotBefore: .distantFuture)
        store.states[live.id] = SourceState(widgetIssue: .signIn, nextRefresh: .distantFuture)
        await store.resumeSession()
        await store.resumeSession() // A second signal must respect the same cooldown.
        await fulfillment(of: [reload], timeout: 5)
        let accounts = try JSONDecoder().decode([WidgetAccount].self, from: Data(contentsOf: url))
        XCTAssertEqual(accounts.count, 3)
        XCTAssertEqual(accounts.first?.isLive, true)
        XCTAssertNil(accounts.first?.issue)
        XCTAssertEqual(accounts.first?.snapshot?.resets.items.count, 0)
        for source in [manual, paused, limited] { XCTAssertNil(store.states[source.id]?.lastAttempt) }
        let calls = try String(contentsOf: root.appendingPathComponent("calls.jsonl"), encoding: .utf8)
        XCTAssertEqual(calls.split(separator: "\n").count, 1)
        XCTAssertFalse(calls.contains("--models"))
        XCTAssertFalse(calls.contains("--confirmed-reset"))
        XCTAssertNil(store.storageError)
    }
}
