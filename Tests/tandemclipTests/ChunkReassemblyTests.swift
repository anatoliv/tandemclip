import XCTest
import AppKit
@testable import tandemclip

/// Chunk reassembly edge cases: slow transfers, re-sliced retries, and the
/// memory a trusted peer can make us hold for incomplete transfers.
@MainActor
final class ChunkReassemblyTests: XCTestCase {
    private var savedItems: [NSPasteboardItem] = []
    private var savedMaxClip: Any?

    override func setUp() async throws {
        try await super.setUp()
        savedMaxClip = UserDefaults.standard.object(forKey: "maxClipBytes")
        savedItems = (NSPasteboard.general.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for t in item.types {
                if let d = item.data(forType: t) { copy.setData(d, forType: t) }
            }
            return copy
        }
    }

    override func tearDown() async throws {
        if let v = savedMaxClip { UserDefaults.standard.set(v, forKey: "maxClipBytes") }
        else { UserDefaults.standard.removeObject(forKey: "maxClipBytes") }
        NSPasteboard.general.clearContents()
        if !savedItems.isEmpty { NSPasteboard.general.writeObjects(savedItems) }
        try await super.tearDown()
    }

    private var t: Double = Date().timeIntervalSince1970
    private let peer = DeviceIdentity()

    private func makeEngine() -> SyncEngine {
        let engine = SyncEngine(config: Config())
        engine.config.historyEnabled = true
        let savedMode = engine.config.mode
        let savedAuto = engine.config.autoApplyIncoming
        engine.config.mode = .manual
        engine.config.autoApplyIncoming = true
        let saved = engine.config.trustedDevices
        var trusted = saved
        trusted["d-test-peer"] = peer.publicKeyBase64
        engine.config.trustedDevices = trusted
        addTeardownBlock { @MainActor in
            engine.config.trustedDevices = saved
            engine.config.mode = savedMode
            engine.config.autoApplyIncoming = savedAuto
        }
        engine.clock = { [unowned self] in self.t }
        return engine
    }

    private func innerClip(_ text: String) -> (Message, Data, String) {
        let snap = ClipSnapshot(parts: [.text: Data(text.utf8)])
        var inner = Message(type: .clip, deviceID: "d-test-peer", deviceName: "TestPeer")
        inner.timestamp = t
        inner.hash = snap.hash
        inner.parts = snap.wireParts
        peer.sign(&inner)
        return (inner, try! JSONEncoder().encode(inner), snap.hash)
    }

    private func sendSlice(_ engine: SyncEngine, hash: String, index: Int, total: Int, data: Data, size: Int) {
        var chunk = Message(type: .chunk, deviceID: "d-test-peer", deviceName: "TestPeer")
        chunk.timestamp = t
        chunk.hash = hash
        chunk.size = size
        chunk.chunkIndex = index
        chunk.chunkTotal = total
        chunk.chunkData = data.base64EncodedString()
        peer.sign(&chunk)
        engine.transport.onMessage?(chunk, DeviceIdentity.verifiedPublicKey(for: chunk))
        let done = expectation(description: "delivery")
        DispatchQueue.main.async { done.fulfill() }
        wait(for: [done], timeout: 2)
    }

    /// A transfer still receiving slices after 120 s used to be swept by its
    /// own stale check and never complete.
    func testSlowButProgressingTransferCompletes() {
        let engine = makeEngine()
        let (_, payload, hash) = innerClip("slow " + String(repeating: "s", count: 3_000))
        let slices = ClipChunker.slices(of: payload, sliceBytes: (payload.count / 3) + 1)
        XCTAssertEqual(slices.count, 3)
        for (i, s) in slices.enumerated() {
            if i > 0 { t += 100 }   // 0 s, 100 s, 200 s
            sendSlice(engine, hash: hash, index: s.index, total: s.total, data: s.data, size: payload.count)
        }
        XCTAssertTrue(engine.history.contains { $0.hash == hash })
        engine.deleteHistory(hash: hash)
    }

    /// A retry that re-slices the payload (different total) used to be ignored
    /// until the old entry expired.
    func testResliceWithDifferentTotalRestartsTransfer() {
        let engine = makeEngine()
        let (_, payload, hash) = innerClip("retry " + String(repeating: "r", count: 3_000))
        let first = ClipChunker.slices(of: payload, sliceBytes: (payload.count / 3) + 1)
        sendSlice(engine, hash: hash, index: 0, total: first[0].total, data: first[0].data, size: payload.count)
        for s in ClipChunker.slices(of: payload, sliceBytes: (payload.count / 2) + 1) {
            sendSlice(engine, hash: hash, index: s.index, total: s.total, data: s.data, size: payload.count)
        }
        XCTAssertTrue(engine.history.contains { $0.hash == hash })
        engine.deleteHistory(hash: hash)
    }

    /// Security F8: incomplete transfers under many hashes must not pile up
    /// without bound.
    func testIncompleteTransfersPerDeviceAreBounded() {
        let engine = makeEngine()
        for n in 0..<10 {
            let hash = String(format: "%064x", n + 1)
            sendSlice(engine, hash: hash, index: 0, total: 2, data: Data(repeating: 1, count: 100), size: 200)
        }
        XCTAssertLessThanOrEqual(engine.inboundChunks.count, 4)
    }

    func testIncompleteTransfersShareAGlobalByteBudget() {
        let engine = makeEngine()
        engine.config.maxClipBytes = 10_000   // per transfer 30 000, global 60 000
        for n in 0..<4 {
            let hash = String(format: "%064x", n + 100)
            sendSlice(engine, hash: hash, index: 0, total: 3, data: Data(repeating: 2, count: 20_000), size: 60_000)
        }
        let held = engine.inboundChunks.values.reduce(0) { $0 + $1.bytes }
        XCTAssertLessThanOrEqual(held, 60_000)
    }
}
