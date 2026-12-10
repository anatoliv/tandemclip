import XCTest
import AppKit
@testable import tandemclip

/// Every frame a Mac sends must fit under what a receiver accepts; a frame
/// over the receiver's cap makes it drop the whole connection.
@MainActor
final class FrameSizeTests: XCTestCase {
    private var savedItems: [NSPasteboardItem] = []
    private var savedTrusted: [String: String] = [:]
    private var savedMode: SyncMode = .mirror

    override func setUp() async throws {
        try await super.setUp()
        savedItems = (NSPasteboard.general.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for t in item.types {
                if let d = item.data(forType: t) { copy.setData(d, forType: t) }
            }
            return copy
        }
    }

    override func tearDown() async throws {
        NSPasteboard.general.clearContents()
        if !savedItems.isEmpty { NSPasteboard.general.writeObjects(savedItems) }
        try await super.tearDown()
    }

    func testUntrustedConnectionsGetSmallFrameCap() {
        XCTAssertEqual(Transport.maxFrameBytes(trustedPeer: false, maxClipBytes: 100_000_000), 64_000)
    }

    func testTrustedCapCoversUnchunkedSendsAtAnyLocalSetting() {
        // A receiver set to 1 MB used to accept only 2 MB frames while senders
        // ship up to 6 MB unchunked; it then cancelled the connection.
        for clipCap in [1_000_000, 2_000_000, 5_000_000, 25_000_000, 100_000_000] {
            let cap = Transport.maxFrameBytes(trustedPeer: true, maxClipBytes: clipCap)
            XCTAssertGreaterThan(cap, SyncEngine.legacyFrameLimit, "clip cap \(clipCap)")
            XCTAssertLessThanOrEqual(cap, 48_000_000)
        }
    }

    private func makeEngine(sent: @escaping (Message) -> Void) -> (SyncEngine, DeviceIdentity) {
        let engine = SyncEngine(config: Config())
        engine.config.historyEnabled = true
        savedMode = engine.config.mode
        engine.config.mode = .mirror
        let peer = DeviceIdentity()
        savedTrusted = engine.config.trustedDevices
        var trusted = savedTrusted
        trusted["d-test-peer"] = peer.publicKeyBase64
        engine.config.trustedDevices = trusted
        addTeardownBlock { @MainActor [savedTrusted, savedMode] in
            engine.config.trustedDevices = savedTrusted
            engine.config.mode = savedMode
        }
        engine.transport.sendObserver = { msg, _ in sent(msg) }
        return (engine, peer)
    }

    private func flushMain() {
        let done = expectation(description: "main-queue delivery")
        DispatchQueue.main.async { done.fulfill() }
        wait(for: [done], timeout: 5)
    }

    private func encodedSize(_ m: Message) -> Int { (try? JSONEncoder().encode(m).count) ?? .max }

    private func relay(_ engine: SyncEngine, _ peer: DeviceIdentity, textBytes: Int) -> (Message, String) {
        let text = String(repeating: "relay me ", count: textBytes / 9)
        let snap = ClipSnapshot(parts: [.text: Data(text.utf8)])
        var m = Message(type: .clip, deviceID: "d-test-peer", deviceName: "TestPeer")
        m.timestamp = Date().timeIntervalSince1970
        m.hash = snap.hash
        m.text = text
        m.parts = snap.wireParts
        peer.sign(&m)
        engine.transport.onMessage?(m, DeviceIdentity.verifiedPublicKey(for: m))
        flushMain()
        return (m, snap.hash)
    }

    /// Review round 2: Macs on the previous release only reassemble chunks of
    /// the sender's own clip, so a relay they can take as one frame stays one.
    func testMidSizeRelayStaysOneFrameForPreviousRelease() {
        var sent: [Message] = []
        let (engine, peer) = makeEngine { sent.append($0) }
        let (m, hash) = relay(engine, peer, textBytes: 3_600_000)   // encoded ~8.4 MB
        XCTAssertGreaterThan(encodedSize(m), ClipChunker.directLimit)
        XCTAssertLessThanOrEqual(encodedSize(m), SyncEngine.legacyFrameLimit)

        XCTAssertTrue(engine.history.contains { $0.hash == hash }, "clip applied")
        XCTAssertEqual(sent.map(\.type), [.clip], "relayed as the origin's single signed frame")
        engine.deleteHistory(hash: hash)
    }

    /// Correctness F5: past what any receiver takes as one frame, a relay is
    /// chunked instead of sent as an oversize frame that drops the link.
    func testLargeRelayIsChunked() throws {
        var sent: [Message] = []
        let (engine, peer) = makeEngine { sent.append($0) }
        try XCTSkipIf(engine.config.maxClipBytes < 4_600_000, "needs the default 5 MB clip setting")
        let (m, hash) = relay(engine, peer, textBytes: 4_500_000)   // encoded ~10.5 MB
        XCTAssertGreaterThan(encodedSize(m), SyncEngine.legacyFrameLimit)

        XCTAssertTrue(engine.history.contains { $0.hash == hash }, "clip applied")
        XCTAssertFalse(sent.isEmpty, "clip relayed")
        XCTAssertTrue(sent.allSatisfy { $0.type == .chunk })
        for frame in sent {
            XCTAssertLessThanOrEqual(encodedSize(frame), ClipChunker.directLimit)
        }
        engine.deleteHistory(hash: hash)
    }

    func testChunkThresholdByMessageKind() {
        var own = Message(type: .clip, deviceID: "me", deviceName: "Me")
        XCTAssertEqual(SyncEngine.chunkThreshold(for: own, ownDeviceID: "me"), ClipChunker.directLimit)
        own.deviceID = "origin"
        XCTAssertEqual(SyncEngine.chunkThreshold(for: own, ownDeviceID: "me"), SyncEngine.legacyFrameLimit,
                       "a relayed clip")
        let pin = Message(type: .pin, deviceID: "me", deviceName: "Me")
        XCTAssertEqual(SyncEngine.chunkThreshold(for: pin, ownDeviceID: "me"), SyncEngine.legacyFrameLimit)
    }

    /// A relayed transfer arrives as chunks from the relaying Mac wrapping the
    /// origin's signed clip; the receiver must accept it.
    func testChunkedRelayFromAnotherMacIsAccepted() {
        let (engine, origin) = makeEngine { _ in }
        let text = "relayed " + String(repeating: "y", count: 30_000)
        let snap = ClipSnapshot(parts: [.text: Data(text.utf8)])
        var inner = Message(type: .clip, deviceID: "d-test-peer", deviceName: "TestPeer")
        inner.timestamp = Date().timeIntervalSince1970
        inner.hash = snap.hash
        inner.parts = snap.wireParts
        origin.sign(&inner)
        let payload = try! JSONEncoder().encode(inner)

        // The relayer is a second trusted Mac.
        var trusted = engine.config.trustedDevices
        trusted["d-relay-peer"] = origin.publicKeyBase64
        engine.config.trustedDevices = trusted
        for slice in ClipChunker.slices(of: payload, sliceBytes: 8_000) {
            var chunk = Message(type: .chunk, deviceID: "d-relay-peer", deviceName: "Relay")
            chunk.timestamp = Date().timeIntervalSince1970
            chunk.hash = snap.hash
            chunk.size = payload.count
            chunk.chunkIndex = slice.index
            chunk.chunkTotal = slice.total
            chunk.chunkData = slice.data.base64EncodedString()
            origin.sign(&chunk)
            engine.transport.onMessage?(chunk, DeviceIdentity.verifiedPublicKey(for: chunk))
        }
        flushMain()
        XCTAssertTrue(engine.history.contains { $0.hash == snap.hash })
        engine.deleteHistory(hash: snap.hash)
    }

    /// Services "Send to TandemClip" had no size check and sent one frame.
    func testShareTextRespectsCapAndChunks() {
        var sent: [Message] = []
        let (engine, _) = makeEngine { sent.append($0) }
        let over = String(repeating: "z", count: engine.config.maxClipBytes + 1)
        XCTAssertFalse(engine.shareText(over), "over the clip cap: not sent")
        XCTAssertTrue(sent.isEmpty)

        let big = String(repeating: "share ", count: min(engine.config.maxClipBytes, 4_000_000) / 6)
        _ = engine.shareText(big)
        for frame in sent {
            XCTAssertLessThanOrEqual(encodedSize(frame), ClipChunker.directLimit)
        }
        if let h = engine.history.first?.hash { engine.deleteHistory(hash: h) }
    }
}
