import XCTest
@testable import tandemclip

/// What leaves this Mac, observed as the frames it tries to send, for every
/// setting that is supposed to stop it.
@MainActor
final class OutgoingGateTests: XCTestCase {
    private var engine: SyncEngine!
    private var spy: SendSpy!
    private var t = Date().timeIntervalSince1970

    override func setUp() async throws {
        try await super.setUp()
        fresh()
    }

    private func fresh() {
        engine = .isolated()
        engine.config.mode = .mirror
        engine.config.secretGuardEnabled = true
        engine.clock = { [unowned self] in self.t }
        spy = SendSpy(engine)
    }

    private let credential = "ghp_" + String(repeating: "Z9y8X7w6", count: 5)

    /// Every state in which nothing of ours may go out.
    private var gates: [(name: String, close: (SyncEngine) -> Void)] {
        [("paused", { $0.config.setPaused(true) }),
         ("privacy hold", { $0.config.privacyHold = true }),
         ("receive only", { $0.config.role = .receiveOnly }),
         ("network not allowed", { $0.networkAllowed = { false } })]
    }

    // MARK: Copies

    func testACopyIsSentWhenNothingForbidsIt() {
        let hash = engine.copyLocally("public text")
        XCTAssertEqual(spy.content.map(\.hash), [hash])
    }

    func testACopyStaysHereBehindEveryGate() {
        for gate in gates {
            fresh()
            gate.close(engine)
            engine.copyLocally("private text")
            XCTAssertEqual(spy.content.count, 0, gate.name)
        }
    }

    func testACredentialStaysHere() {
        engine.copyLocally(credential)
        XCTAssertNotNil(engine.heldSecret)
        XCTAssertEqual(spy.content.count, 0)
    }

    func testManualModeAnnouncesWithoutContent() {
        engine.config.mode = .manual
        engine.copyLocally("mine until asked")
        XCTAssertEqual(spy.content.count, 0)
        XCTAssertEqual(spy.announces.count, 1)
    }

    func testFileCopyWithAutoSyncOffAnnouncesOnly() {
        engine.config.syncFiles = false
        let snap = ClipSnapshot(parts: [:], files: [ClipFile(name: "a.txt", data: Data("x".utf8))])
        engine.watcher.onLocalCopy?(snap, snap.hash)
        XCTAssertEqual(spy.content.count, 0)
        XCTAssertEqual(spy.announces.count, 1)
    }

    // MARK: Pulls

    func testPullIsAnsweredToTheAskerOnly() {
        let peer = TestPeer(trustedBy: engine)
        let hash = engine.copyLocally("current clip")
        spy.clear()
        engine.receive(peer.message(.request, at: t))
        XCTAssertEqual(spy.sent.map(\.to), [peer.id])
        XCTAssertEqual(spy.content.map(\.hash), [hash])
    }

    func testPullIsRefusedBehindEveryGate() {
        for gate in gates {
            fresh()
            let peer = TestPeer(trustedBy: engine)
            engine.copyLocally("current clip")
            gate.close(engine)
            spy.clear()
            engine.receive(peer.message(.request, at: t))
            XCTAssertEqual(spy.sent.count, 0, gate.name)
        }
    }

    func testPullsAreThrottledPerDevice() {
        let peer = TestPeer(trustedBy: engine)
        let other = TestPeer(id: "d-other", trustedBy: engine)
        engine.copyLocally("current clip")
        spy.clear()
        engine.receive(peer.message(.request, at: t))
        t += 0.5
        engine.receive(peer.message(.request, at: t))
        XCTAssertEqual(spy.content.count, 1, "second ask within a second")
        engine.receive(other.message(.request, at: t))
        XCTAssertEqual(spy.content.count, 2, "another Mac has its own allowance")
        t += 0.6
        engine.receive(peer.message(.request, at: t))
        XCTAssertEqual(spy.content.count, 3)
    }

    // MARK: Announcements

    private func announce() throws -> Message { try XCTUnwrap(engine.transport.trustedAnnounceProvider?()) }

    func testAnnounceSaysNothingBehindEveryGate() throws {
        let extra: [(name: String, close: (SyncEngine) -> Void)] =
            [("names only", { $0.config.previewLevel = .names })]
        for gate in gates + extra {
            fresh()
            engine.copyLocally("what is on my clipboard")
            gate.close(engine)
            let m = try announce()
            XCTAssertNil(m.hash, gate.name)
            XCTAssertNil(m.size, gate.name)
            XCTAssertNil(m.preview, gate.name)
        }
    }

    func testAnnounceSaysNothingAboutAHeldCredential() throws {
        engine.config.previewLevel = .preview
        engine.copyLocally(credential)
        let m = try announce()
        XCTAssertNil(m.hash)
        XCTAssertNil(m.preview)
    }

    func testPreviewLevelDecidesHowMuchIsAnnounced() throws {
        let hash = engine.copyLocally("first line\n" + String(repeating: "x", count: 200))
        engine.config.previewLevel = .metadata
        var m = try announce()
        XCTAssertEqual(m.hash, hash)
        XCTAssertNil(m.preview)

        engine.config.previewLevel = .preview
        m = try announce()
        let preview = try XCTUnwrap(m.preview)
        XCTAssertEqual(preview.count, 80)
        XCTAssertTrue(preview.hasPrefix("first line x"))
        XCTAssertFalse(preview.contains("\n"))
    }

    // MARK: Explicit shares

    /// "Send to TandemClip" is the user naming this text, so unlike a copy it
    /// isn't second-guessed by Secret guard.
    func testExplicitTextShareIsSentEvenIfItLooksSecret() {
        XCTAssertTrue(engine.shareText(credential))
        XCTAssertEqual(spy.content.count, 1)
    }

    func testExplicitSharesAreRefusedBehindEveryGate() throws {
        let file = TestFiles.directory("shared.txt")
        try Data("x".utf8).write(to: file)
        XCTAssertEqual(engine.shareFiles([file]).sent, 1, "positive twin")
        for gate in gates {
            fresh()
            gate.close(engine)
            XCTAssertFalse(engine.shareText("shared"), gate.name)
            XCTAssertEqual(engine.shareFiles([file]).sent, 0, gate.name)
            XCTAssertEqual(spy.content.count, 0, gate.name)
        }
    }

    // MARK: AI

    /// Titles and translations run on clips by themselves, so privacy hold
    /// has to stop both. The claim in each cache is the sign of a request.
    func testNoTitleOrTranslationDuringPrivacyHold() throws {
        let userLanguage = Locale.current.language.languageCode?.identifier
        let foreign = userLanguage == "fr"
            ? "Das ist ein ziemlich langer Satz, den eigentlich niemand so richtig lesen möchte. "
            : "Ceci est une phrase assez longue que personne ne voudrait vraiment lire aujourd'hui. "
        func attempt(hold: Bool) -> (title: Bool, translation: Bool) {
            fresh()
            let d = engine.config.defaults
            d.set(true, forKey: "aiEnabled")
            d.set("http://127.0.0.1:9/v1/chat/completions", forKey: "aiEndpoint")
            d.set("test-model", forKey: "aiModel")
            d.set("apiKey", forKey: "aiAuthMode")
            engine.config.aiSmartLabels = true
            engine.config.aiTranslateIncoming = true
            engine.config.historyEnabled = true
            engine.config.privacyHold = hold
            let peer = TestPeer(trustedBy: engine)
            let clip = peer.clip(String(repeating: foreign, count: 4), at: t)
            engine.receive(clip)
            let hash = engine.history.first?.hash ?? ""
            XCTAssertFalse(hash.isEmpty, "a hold still receives")
            return (engine.titleCache[hash] != nil, engine.translations[hash] != nil)
        }
        XCTAssertTrue(attempt(hold: false) == (true, true), "positive twin")
        XCTAssertTrue(attempt(hold: true) == (false, false))
    }

    // MARK: Large clips

    /// A large text clip used to carry its text twice, which at the top
    /// setting needed more slices than any Mac accepts: it never arrived.
    func testLargestTextClipFitsTheSliceLimitAndArrivesWhole() throws {
        let size = 100_000_000
        engine.config.maxClipBytes = size
        // Quotes and newlines double in JSON, as in any log or source dump.
        let text = String(repeating: "{\"key\":\"v\"}\n\n\n\n", count: size / 16)
        let hash = engine.copyLocally(text)
        let chunks = spy.sent.map(\.msg).filter { $0.type == .chunk }
        let total = try XCTUnwrap(chunks.first?.chunkTotal)
        XCTAssertEqual(chunks.count, total)
        XCTAssertLessThanOrEqual(total, ClipChunker.maxSlices)
        XCTAssertLessThanOrEqual(total, Transport.maxInboundFrames(maxClipBytes: size, trusted: true))

        let receiver = SyncEngine.isolated()
        receiver.config.maxClipBytes = size
        receiver.config.mode = .mirror
        receiver.config.trustedDevices[engine.config.deviceID] = engine.config.identity.publicKeyBase64
        for chunk in chunks { receiver.receive(chunk) }
        XCTAssertEqual(receiver.history.first?.hash, hash)
    }

    func testSmallTextStillCarriesTheCopyOldVersionsRead() {
        engine.copyLocally("small")
        XCTAssertEqual(spy.content.first?.text, "small")
        XCTAssertNotNil(spy.content.first?.parts)
    }
}
