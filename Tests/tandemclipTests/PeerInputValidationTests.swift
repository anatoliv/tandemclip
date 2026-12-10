import XCTest
import AppKit
@testable import tandemclip

/// Peer-supplied fields are attacker-controlled once any trusted Mac is
/// compromised. These tests deliver signed messages from a trusted peer the
/// way Transport would and check that a crafted `hash` can't reach the
/// filesystem or overwrite unrelated history entries.
@MainActor
final class PeerInputValidationTests: XCTestCase {
    private var root: URL!
    private var savedItems: [NSPasteboardItem] = []
    private var savedTrusted: [String: String] = [:]
    private let peer = DeviceIdentity()

    override func setUp() async throws {
        try await super.setUp()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tandemclip-peer-input-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Received"),
                                                withIntermediateDirectories: true)
        savedItems = (NSPasteboard.general.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for t in item.types {
                if let d = item.data(forType: t) { copy.setData(d, forType: t) }
            }
            return copy
        }
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
        NSPasteboard.general.clearContents()
        if !savedItems.isEmpty { NSPasteboard.general.writeObjects(savedItems) }
        try await super.tearDown()
    }

    private func makeEngine() -> SyncEngine {
        let engine = SyncEngine(config: Config())
        engine.config.historyEnabled = true
        engine.watcher.receivedRoot = root.appendingPathComponent("Received", isDirectory: true)
        savedTrusted = engine.config.trustedDevices
        var trusted = savedTrusted
        trusted["d-test-peer"] = peer.publicKeyBase64
        engine.config.trustedDevices = trusted
        addTeardownBlock { @MainActor [savedTrusted] in engine.config.trustedDevices = savedTrusted }
        return engine
    }

    private func deliver(_ engine: SyncEngine, _ msg: Message) {
        engine.transport.onMessage?(msg, DeviceIdentity.verifiedPublicKey(for: msg))
        let done = expectation(description: "main-queue delivery")
        DispatchQueue.main.async { done.fulfill() }
        wait(for: [done], timeout: 2)
    }

    private func signedDelete(hash: String) -> Message {
        var del = Message(type: .delete, deviceID: "d-test-peer", deviceName: "TestPeer")
        del.timestamp = Date().timeIntervalSince1970
        del.hash = hash
        peer.sign(&del)
        return del
    }

    /// HIGH (security F1): a signed delete whose hash is a relative path must
    /// not delete anything outside the received-file cache.
    func testDeleteWithTraversalHashCannotEscapeReceivedCache() throws {
        let engine = makeEngine()
        let victim = root.appendingPathComponent("victim", isDirectory: true)
        try FileManager.default.createDirectory(at: victim, withIntermediateDirectories: true)
        try Data("keep me".utf8).write(to: victim.appendingPathComponent("data.txt"))

        deliver(engine, signedDelete(hash: "../victim"))

        XCTAssertTrue(FileManager.default.fileExists(atPath: victim.appendingPathComponent("data.txt").path),
                      "a peer-supplied hash must never resolve outside Received/")
    }

    /// An empty or short hash must not wipe the whole cache either.
    func testDeleteWithEmptyHashKeepsReceivedCache() throws {
        let engine = makeEngine()
        let received = root.appendingPathComponent("Received", isDirectory: true)
        let other = received.appendingPathComponent("abcdef012345", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)

        deliver(engine, signedDelete(hash: ""))

        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
    }

    /// A valid 64-hex delete still purges that clip's own cache folder.
    func testDeleteWithValidHashPurgesOnlyItsFolder() throws {
        let engine = makeEngine()
        let hash = String(repeating: "ab", count: 32)
        let received = root.appendingPathComponent("Received", isDirectory: true)
        let mine = received.appendingPathComponent(String(hash.prefix(12)), isDirectory: true)
        let other = received.appendingPathComponent("0123456789ab", isDirectory: true)
        try FileManager.default.createDirectory(at: mine, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)

        deliver(engine, signedDelete(hash: hash))

        XCTAssertFalse(FileManager.default.fileExists(atPath: mine.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
    }

    /// Security F5: a clip whose claimed hash names a different history entry
    /// must not replace that entry; history is keyed by the content's own hash.
    func testIncomingClipCannotClaimAnotherClipsHash() {
        let engine = makeEngine()
        engine.config.mode = .mirror
        let original = ClipSnapshot(parts: [.text: Data("original entry".utf8)])
        engine.watcher.onLocalCopy?(original, original.hash)
        let newer = ClipSnapshot(parts: [.text: Data("newer entry".utf8)])
        engine.watcher.onLocalCopy?(newer, newer.hash)   // original is now an older history row

        let forged = ClipSnapshot(parts: [.text: Data("forged content".utf8)])
        var m = Message(type: .clip, deviceID: "d-test-peer", deviceName: "TestPeer")
        m.timestamp = Date().timeIntervalSince1970
        m.hash = original.hash          // claims to be the original
        m.parts = forged.wireParts
        m.text = forged.plainText
        peer.sign(&m)
        deliver(engine, m)

        let entry = engine.history.first { $0.hash == original.hash }
        XCTAssertEqual(entry?.snapshot.plainText, "original entry",
                       "content under a hash must be the content that hashes to it")
    }

    func testClipHashValidator() {
        XCTAssertTrue(SyncEngine.isValidClipHash(String(repeating: "0f", count: 32)))
        XCTAssertFalse(SyncEngine.isValidClipHash(""))
        XCTAssertFalse(SyncEngine.isValidClipHash("../victim"))
        XCTAssertFalse(SyncEngine.isValidClipHash(String(repeating: "AB", count: 32)))   // uppercase
        XCTAssertFalse(SyncEngine.isValidClipHash(String(repeating: "a", count: 63)))
        XCTAssertFalse(SyncEngine.isValidClipHash(String(repeating: "a", count: 65)))
    }
}
