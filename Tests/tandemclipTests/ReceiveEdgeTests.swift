import XCTest
@testable import tandemclip

/// Limits on what a trusted Mac's messages can do here: chunked transfers,
/// pins and deletes.
@MainActor
final class ReceiveEdgeTests: XCTestCase {
    private var engine: SyncEngine!
    private var spy: SendSpy!
    private var peer: TestPeer!
    private var t = Date().timeIntervalSince1970

    override func setUp() async throws {
        try await super.setUp()
        engine = .isolated()
        engine.config.mode = .mirror
        engine.config.historyEnabled = true
        engine.clock = { [unowned self] in self.t }
        spy = SendSpy(engine)
        peer = TestPeer(trustedBy: engine)
    }

    // MARK: Chunks

    private func chunk(of inner: Data, hash: String, index: Int = 0, total: Int = 1) -> Message {
        peer.message(.chunk, at: t) {
            $0.hash = hash
            $0.chunkIndex = index
            $0.chunkTotal = total
            $0.chunkData = inner.base64EncodedString()
        }
    }

    private func encoded(_ msg: Message) -> Data { try! JSONEncoder().encode(msg) }

    private func assertNothingHappened(_ why: String, line: UInt = #line) {
        XCTAssertTrue(engine.history.isEmpty, why, line: line)
        XCTAssertTrue(engine.inboundChunks.isEmpty, why, line: line)
        XCTAssertNil(engine.pasteboard.string(forType: .string), why, line: line)
    }

    func testAWholeChunkedClipIsApplied() {
        let inner = peer.clip("chunked", at: t)
        engine.receive(chunk(of: encoded(inner), hash: inner.hash!))
        XCTAssertEqual(engine.pasteboard.string(forType: .string), "chunked", "positive twin")
    }

    func testImpossibleSliceNumbersAreRefused() {
        let inner = peer.clip("chunked", at: t)
        for (index, total) in [(0, 257), (0, 0), (0, -1), (-1, 2), (2, 2)] {
            engine.receive(chunk(of: encoded(inner), hash: inner.hash!, index: index, total: total))
            assertNothingHappened("slice \(index) of \(total)")
        }
    }

    func testATamperedChunkIsRefused() {
        let inner = peer.clip("chunked", at: t)
        var tampered = chunk(of: encoded(inner), hash: inner.hash!)
        tampered.chunkData = encoded(peer.clip("swapped", at: t)).base64EncodedString()
        engine.receive(tampered)
        assertNothingHappened("signature no longer matches")
    }

    func testAChunkedClipMustBeWhatItWasSentAs() {
        let clip = peer.clip("chunked", at: t)
        engine.receive(chunk(of: encoded(clip), hash: String(repeating: "a", count: 64)))
        assertNothingHappened("inner hash differs")
        let delete = peer.message(.delete, at: t) { $0.hash = clip.hash }
        engine.receive(chunk(of: encoded(delete), hash: clip.hash!))
        assertNothingHappened("only content is ever chunked")
        engine.receive(chunk(of: Data("not a message".utf8), hash: clip.hash!))
        assertNothingHappened("garbage")
    }

    func testAChunkedClipFromAnUntrustedOriginIsRefused() {
        let stranger = TestPeer(id: "d-stranger")
        let inner = stranger.clip("smuggled", at: t)
        engine.receive(chunk(of: encoded(inner), hash: inner.hash!))
        assertNothingHappened("a trusted carrier doesn't vouch for the origin")
    }

    func testOversizeTransferStopsAtTheByteCap() {
        engine.config.maxClipBytes = 1_000   // cap 3 000
        let hash = String(repeating: "b", count: 64)
        for i in 0..<5 { engine.receive(chunk(of: Data(count: 1_000), hash: hash, index: i, total: 10)) }
        XCTAssertEqual(engine.inboundChunks.values.first?.bytes, 3_000)
    }

    func testARepeatedSliceCountsOnce() {
        let hash = String(repeating: "c", count: 64)
        engine.receive(chunk(of: Data(count: 100), hash: hash, index: 0, total: 3))
        t += 1   // a new signature, so the replay guard isn't what stops it
        engine.receive(chunk(of: Data(count: 100), hash: hash, index: 0, total: 3))
        XCTAssertEqual(engine.inboundChunks.values.first?.bytes, 100)
    }

    func testAnAbandonedTransferIsForgotten() {
        let old = String(repeating: "d", count: 64), new = String(repeating: "e", count: 64)
        engine.receive(chunk(of: Data(count: 100), hash: old, index: 0, total: 3))
        t += 121
        engine.receive(chunk(of: Data(count: 100), hash: new, index: 0, total: 3))
        XCTAssertEqual(engine.inboundChunks.keys.map { $0 }, ["\(peer.id)|\(new)"])
    }

    // MARK: Pins

    private func pin(_ text: String, at time: Double? = nil) -> Message {
        let snap = ClipSnapshot(parts: [.text: Data(text.utf8)])
        return peer.message(.pin, at: time ?? t) {
            $0.hash = snap.hash
            $0.parts = snap.wireParts
        }
    }

    func testIncomingPinIsKeptAndRelayedOnce() {
        let msg = pin("keep")
        engine.receive(msg)
        engine.receive(msg)
        XCTAssertEqual(engine.pins.count, 1)
        XCTAssertEqual(spy.types, [.pin])
    }

    func testOversizeStaleAndUnsignedPinsAreRefused() {
        engine.config.maxClipBytes = 1_000
        engine.receive(pin(String(repeating: "x", count: 2_001)))
        engine.receive(pin("stale", at: t - 601))
        let valid = pin("unsigned")
        var unsigned = Message(type: .pin, deviceID: peer.id, deviceName: peer.name)
        unsigned.timestamp = t; unsigned.hash = valid.hash; unsigned.parts = valid.parts
        engine.transport.onMessage?(unsigned, nil)
        XCTAssertTrue(engine.pins.isEmpty)
        engine.config.setPaused(true)
        engine.receive(pin("paused"))
        XCTAssertTrue(engine.pins.isEmpty, "a pin is content, so pause stops it")
    }

    func testPinningAHeldCredentialKeepsItHere() {
        engine.config.secretGuardEnabled = true
        engine.copyLocally("ghp_" + String(repeating: "Z9y8X7w6", count: 5))
        spy.clear()
        XCTAssertTrue(engine.pin(engine.history[0]))
        XCTAssertEqual(engine.pins.count, 1, "pinned on this Mac")
        XCTAssertEqual(spy.sent.count, 0, "and only on this Mac")
    }

    func testTheOldestPinMakesRoom() {
        for n in 0...PinStore.maxPins { engine.receive(pin("pin \(n)")) }
        XCTAssertEqual(engine.pins.count, PinStore.maxPins)
        XCTAssertEqual(engine.pins.first?.snapshot?.plainText, "pin \(PinStore.maxPins)")
        XCTAssertFalse(engine.pins.contains { $0.snapshot?.plainText == "pin 0" })
    }

    func testAPinGoesBackOnTheClipboard() {
        engine.receive(pin("from the pin"))
        engine.applyPinned(hash: engine.pins[0].hash)
        XCTAssertEqual(engine.pasteboard.string(forType: .string), "from the pin")
    }

    // MARK: Deletes

    func testUnsignedDeleteIsIgnored() {
        let hash = engine.copyLocally("keep me")
        var m = Message(type: .delete, deviceID: peer.id, deviceName: peer.name)
        m.timestamp = t; m.hash = hash
        engine.transport.onMessage?(m, nil)
        XCTAssertEqual(engine.history.first?.hash, hash)
    }

    func testDeleteIsHonoredAndRelayedOnce() {
        let hash = engine.copyLocally("remove me")
        spy.clear()
        let m = peer.message(.delete, at: t) { $0.hash = hash }
        engine.receive(m)
        engine.receive(m)
        XCTAssertTrue(engine.history.isEmpty)
        XCTAssertEqual(spy.types, [.delete])
    }

    func testDeletingTheCurrentClipClearsTheClipboard() {
        let msg = peer.clip("on the clipboard", at: t)
        engine.receive(msg)
        XCTAssertEqual(engine.pasteboard.string(forType: .string), "on the clipboard")
        engine.receive(peer.message(.delete, at: t) { $0.hash = msg.hash })
        XCTAssertNil(engine.pasteboard.string(forType: .string))
    }
}
