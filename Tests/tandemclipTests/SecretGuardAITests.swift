import XCTest
@testable import tandemclip

/// Secret guard is the backstop for credentials copied from apps that don't
/// mark them concealed. A held clip must never be sent to the AI endpoint,
/// whether for a smart title or as Ask context.
@MainActor
final class SecretGuardAITests: XCTestCase {
    private let keys = ["aiEnabled", "aiEndpoint", "aiModel", "aiAuthMode", "aiSmartLabels",
                        "secretGuardEnabled", "privacyHold", "historyEnabled"]
    private var saved: [String: Any] = [:]

    override func setUp() async throws {
        try await super.setUp()
        for k in keys { if let v = UserDefaults.standard.object(forKey: k) { saved[k] = v } }
    }

    override func tearDown() async throws {
        for k in keys {
            if let v = saved[k] { UserDefaults.standard.set(v, forKey: k) }
            else { UserDefaults.standard.removeObject(forKey: k) }
        }
        try await super.tearDown()
    }

    /// AI configured against a closed local port: the claim in titleCache is
    /// the observable "a request was started" signal.
    private func makeEngine() -> SyncEngine {
        let engine = SyncEngine(config: Config())
        let d = UserDefaults.standard
        d.set(true, forKey: "aiEnabled")
        d.set("http://127.0.0.1:9/v1/chat/completions", forKey: "aiEndpoint")
        d.set("test-model", forKey: "aiModel")
        d.set("apiKey", forKey: "aiAuthMode")
        d.set(true, forKey: "aiSmartLabels")
        d.set(true, forKey: "secretGuardEnabled")
        d.set(false, forKey: "privacyHold")
        engine.config.historyEnabled = true
        return engine
    }

    /// A long credential-shaped text (> 200 chars so smart titles would run).
    /// Assembled at runtime so the source never holds a key-shaped literal
    /// (the public-mirror guard refuses one).
    private let secretFixture = "-----BEGIN " + "OPENSSH PRIVATE" + " KEY-----\n"
        + String(repeating: "b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW\n", count: 5)
        + "-----END " + "OPENSSH PRIVATE" + " KEY-----"

    func testSecretHeldClipIsNotSentForSmartTitle() {
        let engine = makeEngine()
        XCTAssertNotNil(SecretGuard.assess(secretFixture), "fixture must look like a credential")
        let snap = ClipSnapshot(parts: [.text: Data(secretFixture.utf8)])
        engine.watcher.onLocalCopy?(snap, snap.hash)

        XCTAssertEqual(engine.heldSecret?.hash, snap.hash)
        XCTAssertNil(engine.titleCache[snap.hash], "a held secret must not start a smart-title request")
    }

    func testOrdinaryLongClipStillGetsSmartTitleRequest() {
        let engine = makeEngine()
        let text = String(repeating: "The quick brown fox jumps over the lazy dog. ", count: 6)
        XCTAssertNil(SecretGuard.assess(text))
        let snap = ClipSnapshot(parts: [.text: Data(text.utf8)])
        engine.watcher.onLocalCopy?(snap, snap.hash)
        XCTAssertNotNil(engine.titleCache[snap.hash], "positive twin: smart titles still run")
    }

    func testSecretLookingHistoryIsExcludedFromAIContext() {
        let engine = makeEngine()
        let secret = ClipSnapshot(parts: [.text: Data(secretFixture.utf8)])
        engine.watcher.onLocalCopy?(secret, secret.hash)
        let plain = ClipSnapshot(parts: [.text: Data("meeting moved to 3pm".utf8)])
        engine.watcher.onLocalCopy?(plain, plain.hash)   // secret is no longer the held clip

        let items = engine.history
        XCTAssertFalse(engine.isAIContextEligible(items.first { $0.hash == secret.hash }!))
        XCTAssertTrue(engine.isAIContextEligible(items.first { $0.hash == plain.hash }!))
    }

    /// Review round 2: SecretGuard.assess skips text over 10,000 characters,
    /// so a credential inside a long dump still reached the AI endpoint.
    func testCredentialInsideLongTextIsCaught() {
        let filler = String(repeating: "release notes line with nothing secret in it\n", count: 300)
        XCTAssertGreaterThan(filler.count, 10_000)
        XCTAssertNil(SecretGuard.assess(filler + secretFixture), "assess alone skips it")
        XCTAssertTrue(SyncEngine.containsSecret(filler + secretFixture))
        XCTAssertTrue(SyncEngine.containsSecret(secretFixture + filler))
        XCTAssertFalse(SyncEngine.containsSecret(filler + filler), "positive twin")
    }

    /// Review round 2: the picker's Summarize button sent held or
    /// credential-shaped clips to the AI endpoint.
    func testSummarizeRefusesSecretLookingClip() {
        let engine = makeEngine()
        let secret = ClipSnapshot(parts: [.text: Data(secretFixture.utf8)])
        engine.watcher.onLocalCopy?(secret, secret.hash)
        let plain = ClipSnapshot(parts: [.text: Data("meeting moved to 3pm".utf8)])
        engine.watcher.onLocalCopy?(plain, plain.hash)

        let model = PickerModel(onPickHistory: { _ in }, onPullPeer: { _ in }, onDropFiles: { _ in },
                                onDeleteHistory: { _ in }, onClose: {})
        model.privacyHold = false
        model.isAIEligible = { engine.isAIContextEligible($0) }
        var requested: [String] = []
        model.makeSummaryStream = { text in requested.append(text); return nil }

        model.summarize(engine.history.first { $0.hash == secret.hash }!)
        XCTAssertTrue(requested.isEmpty, "a credential-shaped clip is never handed to the endpoint")
        model.summarize(engine.history.first { $0.hash == plain.hash }!)
        XCTAssertEqual(requested, ["meeting moved to 3pm"], "positive twin")
    }
}
