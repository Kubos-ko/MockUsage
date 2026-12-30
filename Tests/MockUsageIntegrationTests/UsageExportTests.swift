import Combine
import XCTest
import UsageCore
@testable import MockUsage

private final class FakeVault: ExportVault {
    var items = [UUID: ExportBinding]()
    func add(_ binding: ExportBinding, id: UUID) throws { items[id] = binding }
    func load(_ id: UUID) throws -> ExportBinding {
        guard let item = items[id] else { throw ExportError.storage }
        return item
    }
    func remove(_ id: UUID) { items[id] = nil }
}

private final class StubGateway {
    var requests = [URLRequest]()
    var provider = "anthropic"
    var status = 200
    var validity = 180.0
    var onExchange: (@MainActor () async -> Void)?
    var credential = "mg_tel_" + String(repeating: "a", count: 43)
    let proof = "mg_pair_" + String(repeating: "b", count: 43)

    func respond(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        let url = try XCTUnwrap(request.url)
        let body: [String: Any]
        switch url.lastPathComponent {
        case "claim":
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions.insert(.withFractionalSeconds)
            body = ["device": "Desk", "provider": provider, "check": "01234567", "claim": proof,
                    "expires_at": formatter.string(from: Date().addingTimeInterval(validity))]
        case "exchange":
            await onExchange?()
            body = ["id": UUID().uuidString, "token": credential]
        case "plan-snapshots":
            body = ["imported": 1, "duplicates": 0]
        default: throw ExportError.response
        }
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status,
                                                     httpVersion: nil, headerFields: ["Retry-After": "180"]))
        return (try JSONSerialization.data(withJSONObject: body), response)
    }
}

final class UsageExportTests: XCTestCase {
    let source = Source(name: "Private", container: "private-container", provider: .claude)
    let origin = "https://telemetry.example.org"
    let code = "ABCDEFGHIJKLMNOP"
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let stub = StubGateway()
    private let vault = FakeVault()

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private func reading() throws -> UsageSnapshot {
        let now = Date().timeIntervalSince1970
        let fixture = """
        {"provider":"claude","accountKey":"\(String(repeating: "c", count: 64))",
         "plan":"private-plan","capturedAt":\(now),
         "runtime":{"providerVersion":"1.0.0","adapterID":"private-adapter","protocolVersion":1,
         "resetSupported":true,"compatibility":"private-text","compatibilityStatus":"verified"},
         "windows":[
           {"id":"five_hour","title":"private-title","scope":"All models","usedPercent":15.25,"durationSeconds":18000},
           {"id":"seven_day","title":"private-title","scope":"Sonnet","usedPercent":60,"resetsAt":\(now+300)},
           {"id":"scoped-2","title":"private-title","scope":"private-label","usedPercent":10},
           {"id":"scoped-3","title":"private-title","scope":"Sonnet","usedPercent":20},
           {"id":"unknown","title":"private-title","scope":"unknown","usedPercent":10}],
         "extra":{"title":"private-title","balance":3.5,"unit":"USD"},
         "resets":{"state":"available","message":"private-note","items":[
           {"id":"private-id","scope":"private-scope","title":"private-title","count":2,"expiresAt":\(now+600),
            "providerGrantID":"private-grant","confirmationBinding":"private-confirm"},
           {"id":"private-old","scope":"private-scope","title":"private-title","count":5,"expiresAt":\(now-600)}]},
         "offers":[{"title":"private-title","detail":"private-detail"},
           {"title":"private-title","detail":"private-detail","kind":"allowance_percent","amount":42},
           {"title":"private-title","detail":"private-detail","kind":"allowance_percent","amount":110},
           {"title":"private-title","detail":"private-detail","kind":"private-kind","amount":2},
           {"title":"private-title","detail":"private-detail","kind":"cloud_usd","amount":12}],
         "models":[{"name":"private-model"}],"warnings":["private-warning"]}
        """
        return try JSONDecoder().decode(UsageSnapshot.self, from: Data(fixture.utf8))
    }

    @MainActor private func store(live: Bool = true) throws -> UsageStore {
        let store = UsageStore(directory: root, widgetURL: root.appendingPathComponent("widget.json"),
                               gateway: GatewayClient(send: stub.respond), vault: vault) {}
        store.configuration.sources = [source]
        store.states[source.id] = SourceState(snapshot: try reading(), isLive: live)
        return store
    }

    @MainActor private func pair(_ store: UsageStore) async throws {
        let claim = try await store.beginPairing(source, origin: origin + "/", code: code)
        XCTAssertEqual(claim.check, "01234567")
        XCTAssertEqual(stub.requests.count, 1)
        XCTAssertTrue(vault.items.isEmpty)
        try await store.finishPairing(claim, source: source)
        XCTAssertEqual(stub.requests.count, 2)
        XCTAssertEqual(vault.items.count, 1)
    }

    @MainActor func testOptInHandshakeAndMinimalUpload() async throws {
        let store = try store()
        XCTAssertNil(store.exportFresh(source))
        XCTAssertTrue(stub.requests.isEmpty)
        try await pair(store)
        let saved = try String(contentsOf: root.appendingPathComponent("configuration.json"), encoding: .utf8)
        for excluded in [stub.credential, stub.proof, code, origin, String(repeating: "c", count: 64)] {
            XCTAssertFalse(saved.contains(excluded))
        }
        let upload = try XCTUnwrap(store.exportFresh(source))
        XCTAssertNil(store.exportFresh(source))
        await upload.value
        XCTAssertEqual(stub.requests.map(\.url?.path), ["pairing/claim", "pairing/exchange", "plan-snapshots"].map {
            "/gateway/v1/telemetry/" + $0
        })
        for request in stub.requests {
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertNil(request.url?.query)
            XCTAssertFalse(request.httpShouldHandleCookies)
        }
        XCTAssertNil(stub.requests[0].value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(stub.requests[1].value(forHTTPHeaderField: "Authorization"), "Bearer " + stub.proof)
        XCTAssertEqual(stub.requests[2].value(forHTTPHeaderField: "Authorization"), "Bearer " + stub.credential)
        let body = try XCTUnwrap(stub.requests[2].httpBody)
        let text = String(decoding: body, as: UTF8.self)
        for excluded in ["private", "Private", stub.proof, stub.credential, code, "accountKey", "container", "device"] {
            XCTAssertFalse(text.contains(excluded))
        }
        let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: [[String: Any]]])
        let event = try XCTUnwrap(envelope["snapshots"]?.first)
        XCTAssertEqual(Set(event.keys), ["event_id","account_ref","observed_at","adapter","version","windows","offers"])
        XCTAssertEqual(event["adapter"] as? String, "mockusage")
        let windows = try XCTUnwrap(event["windows"] as? [[String: Any]])
        XCTAssertEqual(windows.compactMap { $0["bucket"] as? String }, ["session", "weekly", "weekly"])
        XCTAssertEqual(windows[0]["percent"] as? Double, 15.25)
        XCTAssertEqual(windows[0]["scope"] as? String, "all")
        XCTAssertEqual(windows[1]["scope"] as? String, "sonnet")
        XCTAssertTrue((windows[2]["scope"] as? String)?.hasPrefix("model-") == true)
        let offers = try XCTUnwrap(event["offers"] as? [[String: Any]])
        XCTAssertEqual(offers.compactMap { $0["kind"] as? String }, ["extra_usd", "reset", "allowance_percent", "cloud_usd"])
        XCTAssertEqual(offers.compactMap { $0["amount"] as? Double }, [3.5, 2, 42, 12])
        store.disconnectExport(source)
        XCTAssertTrue(vault.items.isEmpty)
        let restarted = try self.store()
        XCTAssertTrue(restarted.configuration.exportItems.isEmpty)
    }

    @MainActor func testPendingApprovalAndCredentialValidation() async throws {
        let store = try store()
        let claim = try await store.beginPairing(source, origin: origin, code: code)
        stub.status = 409
        do { try await store.finishPairing(claim, source: source); XCTFail() }
        catch { XCTAssertEqual(error as? ExportError, .pending) }
        stub.status = 200
        stub.credential = "wrong-token-type"
        do { try await store.finishPairing(claim, source: source); XCTFail() }
        catch { XCTAssertEqual(error as? ExportError, .exchangeUncertain) }
        XCTAssertTrue(vault.items.isEmpty)
        XCTAssertTrue(store.configuration.exportItems.isEmpty)
    }

    @MainActor func testRejectsWrongProviderExpiredClaimAndAccountSwitch() async throws {
        let store = try store()
        stub.provider = "openai"
        do { _ = try await store.beginPairing(source, origin: origin, code: code); XCTFail() }
        catch { XCTAssertEqual(error as? ExportError, .pairing) }
        stub.provider = "anthropic"
        stub.validity = -5
        do { _ = try await store.beginPairing(source, origin: origin, code: code); XCTFail() }
        catch { XCTAssertEqual(error as? ExportError, .pairing) }
        stub.validity = 120
        let claim = try await store.beginPairing(source, origin: origin, code: code)
        store.states[source.id]?.snapshot?.accountKey = String(repeating: "d", count: 64)
        do { try await store.finishPairing(claim, source: source); XCTFail() }
        catch { XCTAssertEqual(error as? ExportError, .account) }
        XCTAssertEqual(stub.requests.count, 3)
        XCTAssertTrue(vault.items.isEmpty)
    }

    @MainActor func testRejectsUnverifiedStaleMissingFingerprintAndCachedReadings() async throws {
        let store = try store(live: false)
        XCTAssertThrowsError(try store.exportIdentity(for: source))
        store.states[source.id]?.isLive = true
        store.states[source.id]?.snapshot?.runtime?.compatibilityStatus = "unverified"
        XCTAssertThrowsError(try store.exportIdentity(for: source))
        store.states[source.id]?.snapshot = try reading()
        store.states[source.id]?.snapshot?.capturedAt -= 1000
        XCTAssertThrowsError(try store.exportIdentity(for: source))
        store.states[source.id]?.snapshot = try reading()
        store.states[source.id]?.snapshot?.accountKey = "raw-account"
        XCTAssertThrowsError(try store.exportIdentity(for: source))
        store.states[source.id]?.snapshot?.accountKey = nil
        XCTAssertThrowsError(try store.exportIdentity(for: source))
        XCTAssertTrue(stub.requests.isEmpty)
    }

    @MainActor func testRateLimitAndAccountChange() async throws {
        let store = try store()
        try await pair(store)
        stub.status = 429
        await store.exportFresh(source)?.value
        stub.status = 200
        await store.exportFresh(source)?.value
        XCTAssertEqual(stub.requests.count, 3)
        XCTAssertEqual(vault.items.count, 1)
        store.states[source.id]?.snapshot?.accountKey = String(repeating: "d", count: 64)
        await store.exportFresh(source)?.value
        XCTAssertEqual(stub.requests.count, 3)
        XCTAssertTrue(vault.items.isEmpty)
        XCTAssertNil(store.configuration.exportItems[source.id])
    }

    @MainActor func testRestartRejectsCacheAndDisconnectsOnRevocation() async throws {
        let store = try store()
        try await pair(store)
        let restarted = try self.store(live: false)
        await restarted.exportFresh(source)?.value
        XCTAssertEqual(stub.requests.count, 2)
        stub.status = 401
        restarted.states[source.id]?.isLive = true
        await restarted.exportFresh(source)?.value
        XCTAssertEqual(stub.requests.count, 3)
        XCTAssertTrue(vault.items.isEmpty)
        XCTAssertNil(restarted.exportFresh(source))
    }

    @MainActor func testConcurrentRefreshStaysDueUntilPairingIsSaved() async throws {
        let store = try store()
        store.configuration.dockerPath = root.appendingPathComponent("no-docker").path
        let source = self.source
        store.states[source.id]?.nextRefresh = .distantPast
        stub.onExchange = { [weak store] in
            await store?.refresh(source)
            XCTAssertNil(store?.states[source.id]?.lastAttempt)
            XCTAssertEqual(store?.states[source.id]?.nextRefresh, .distantPast)
        }
        try await pair(store)
        XCTAssertNotNil(store.configuration.exportItems[source.id])
        await store.refresh(source)
        XCTAssertNotNil(store.states[source.id]?.lastAttempt)
    }

    @MainActor func testIdentityLostDuringExchangeRequiresRevocation() async throws {
        let store = try store()
        let source = self.source
        stub.onExchange = { [weak store] in
            store?.states[source.id]?.snapshot?.accountKey = String(repeating: "d", count: 64)
        }
        let claim = try await store.beginPairing(source, origin: origin, code: code)
        do { try await store.finishPairing(claim, source: source); XCTFail() }
        catch { XCTAssertEqual(error as? ExportError, .revokeDevice) }
        XCTAssertEqual(store.exportStatus[source.id], ExportError.revokeDevice.message)
        XCTAssertTrue(vault.items.isEmpty)
        XCTAssertTrue(store.configuration.exportItems.isEmpty)
    }

    @MainActor func testPartialResetsDoNotExportACount() async throws {
        let store = try store()
        var snapshot = try reading()
        snapshot.resets.state = "partial"
        let event = try ExportReading(snapshot, identity: store.exportIdentity(for: source))
        XCTAssertFalse(event.offers.contains { $0.kind == "reset" })
        XCTAssertFalse(event.windows.isEmpty)
    }

    @MainActor func testFailedPersistenceRollsBackCredential() async throws {
        let store = try store()
        let claim = try await store.beginPairing(source, origin: origin, code: code)
        try Data().write(to: root)
        do { try await store.finishPairing(claim, source: source); XCTFail() }
        catch { XCTAssertEqual(error as? ExportError, .revokeDevice) }
        XCTAssertEqual(store.exportStatus[source.id], ExportError.revokeDevice.message)
        XCTAssertTrue(vault.items.isEmpty)
        XCTAssertTrue(store.configuration.exportItems.isEmpty)
    }

    @MainActor func testAutomaticGPTMockExportAndLocalUIOnGatewayFailure() async throws {
        let store = try store()
        let account = Source(name: "Private", container: "simulation-only", provider: .gptmock)
        let executable = root.appendingPathComponent("simulated-docker")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let fixture = try XCTUnwrap(Bundle.module.url(forResource: "simulated-docker", withExtension: "py"))
        try FileManager.default.copyItem(at: fixture, to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let scenario = ["version": "2026.11.16", "status": "verified", "accountKey": String(repeating: "d", count: 64)]
        try JSONEncoder().encode(scenario).write(to: root.appendingPathComponent("scenario.json"))
        store.configuration.sources = [account]
        store.configuration.dockerPath = executable.path
        store.configuration.dockerContext = "offline-simulation"
        store.configuration.notifications = false
        await store.refresh(account)
        XCTAssertTrue(stub.requests.isEmpty)
        stub.provider = "openai"
        let claim = try await store.beginPairing(account, origin: origin, code: code)
        try await store.finishPairing(claim, source: account)
        stub.status = 503
        let attempted = expectation(description: "The next successful read starts an upload")
        let observation = store.$exportStatus.first { $0[account.id] == ExportError.response.message }
            .sink { _ in attempted.fulfill() }
        defer { observation.cancel() }
        store.states[account.id]?.lastAttempt = nil
        await store.refresh(account)
        await fulfillment(of: [attempted], timeout: 2)
        XCTAssertEqual(stub.requests.count, 3)
        XCTAssertTrue(store.menuTitle.contains("42"))
        XCTAssertEqual(store.widgetAccounts.first?.snapshot?.mostUsed, 42)
        var paused = account
        paused.enabled = false
        store.saveSource(paused)
        XCTAssertEqual(vault.items.count, 1)
        paused.container = "replacement"
        store.saveSource(paused)
        XCTAssertTrue(vault.items.isEmpty)
        XCTAssertTrue(store.configuration.exportItems.isEmpty)
    }

    func testRejectsUnsafeDestinationsAndRedirects() throws {
        for value in ["http://localhost", "https://a.example.org/path", "https://user@example.invalid", origin + "?q",
                      origin + "#fragment", origin + ":65536", origin + ":0", origin + "\\@other.example.org"] {
            XCTAssertThrowsError(try GatewayClient.origin(value))
        }
        XCTAssertEqual(try GatewayClient.origin(origin + ":8443/"), origin + ":8443")
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let url = try XCTUnwrap(URL(string: origin))
        let redirect = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 307, httpVersion: nil, headerFields: nil))
        var refused = false
        ExportTransport().urlSession(session, task: session.dataTask(with: url),
            willPerformHTTPRedirection: redirect, newRequest: URLRequest(url: url)) { refused = $0 == nil }
        XCTAssertTrue(refused)
    }
}
