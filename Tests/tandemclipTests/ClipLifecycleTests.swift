import XCTest
import AppKit
@testable import tandemclip

/// Delete, pull and release paths that act on the local clipboard or reply
/// to a peer long after the original copy.
@MainActor
final class ClipLifecycleTests: XCTestCase {
    private var savedItems: [NSPasteboardItem] = []
    private var root: URL!
    private var t: Double = Date().timeIntervalSince1970
    private let peer = DeviceIdentity()
    private let keys = ["secretGuardEnabled", "mode", "privacyHold", "paused", "startPaused",
                        "role", "networkAllowlistEnabled"]
    private var saved: [String: Any] = [:]

    override func setUp() async throws {
        try await super.setUp()
        for k in keys { if let v = UserDefaults.standard.object(forKey: k) { saved[k] = v } }
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tandemclip-lifecycle-\(UUID().uuidString)", isDirectory: true)
        savedItems = (NSPasteboard.general.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for t in item.types {
                if let d = item.data(forType: t) { copy.setData(d, forType: t) }
            }
            return copy
        }
    }

    override func tearDown() async throws {
        for k in keys {
            if let v = saved[k] { UserDefaults.standard.set(v, forKey: k) }
            else { UserDefaults.standard.removeObject(forKey: k) }
        }
        try? FileManager.default.removeItem(at: root)
        NSPasteboard.general.clearContents()
        if !savedItems.isEmpty { NSPasteboard.general.writeObjects(savedItems) }
        try await super.tearDown()
    }

    private func makeEngine(mode: SyncMode = .mirror) -> SyncEngine {
        // Pin the settings that gate sending and receiving, so a paused or
        // send-only test Mac can't make a drop assertion pass vacuously.
        let d = UserDefaults.standard
        d.set(false, forKey: "paused"); d.set(false, forKey: "startPaused")
        d.set(Role.sendReceive.rawValue, forKey: "role"); d.set(false, forKey: "networkAllowlistEnabled")
        let engine = SyncEngine(config: Config())
        engine.config.historyEnabled = true
        engine.config.mode = mode
        UserDefaults.standard.set(false, forKey: "privacyHold")
        engine.watcher.receivedRoot = root
        let savedTrusted = engine.config.trustedDevices
        var trusted = savedTrusted
        trusted["d-test-peer"] = peer.publicKeyBase64
        engine.config.trustedDevices = trusted
        addTeardownBlock { @MainActor in engine.config.trustedDevices = savedTrusted }
        engine.clock = { [unowned self] in self.t }
        return engine
    }

    private func deliver(_ engine: SyncEngine, _ msg: Message) {
        engine.transport.onMessage?(msg, DeviceIdentity.verifiedPublicKey(for: msg))
        let done = expectation(description: "main-queue delivery")
        DispatchQueue.main.async { done.fulfill() }
        wait(for: [done], timeout: 2)
    }

    /// Correctness F3: deleting X must not wipe a newer clipboard that the
    /// watcher skipped (e.g. a password manager's concealed item).
    func testDeleteKeepsNewerSkippedClipboardContent() {
        let engine = makeEngine()
        let snap = ClipSnapshot(parts: [.text: Data("delete target".utf8)])
        engine.watcher.onLocalCopy?(snap, snap.hash)

        // A newer copy the watcher never reported to the engine.
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("newer secret copy", forType: .string)

        engine.deleteHistory(hash: snap.hash)
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "newer secret copy")
    }

    /// Positive twin: deleting the clip the pasteboard still holds clears it.
    func testDeleteClearsPasteboardWhenItStillHoldsTheClip() {
        let engine = makeEngine()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("still here", forType: .string)
        let snap = ClipSnapshot(parts: [.text: Data("still here".utf8)])
        engine.watcher.onLocalCopy?(snap, snap.hash)

        engine.deleteHistory(hash: snap.hash)
        XCTAssertNil(NSPasteboard.general.string(forType: .string))
    }

    /// Correctness F4: a pull reply carries the copy time, so a receiver
    /// drops it as stale when the copy is over 10 minutes old.
    func testPullReplyIsStampedWithSendTime() throws {
        let engine = makeEngine()
        var sent: [Message] = []
        engine.transport.sendObserver = { msg, _ in sent.append(msg) }
        let snap = ClipSnapshot(parts: [.text: Data("copied long ago".utf8)])
        engine.watcher.onLocalCopy?(snap, snap.hash)
        sent.removeAll()

        t += 900   // fifteen minutes later a peer pulls
        var req = Message(type: .request, deviceID: "d-test-peer", deviceName: "TestPeer")
        req.timestamp = t
        peer.sign(&req)
        deliver(engine, req)

        let reply = try XCTUnwrap(sent.first { $0.type == .clip }, "pull served")
        XCTAssertLessThanOrEqual(t - reply.timestamp, 600, "reply must be fresh for the receiver")
    }

    func testReleasedSecretHoldIsStampedWithSendTime() throws {
        let engine = makeEngine()
        UserDefaults.standard.set(true, forKey: "secretGuardEnabled")
        var sent: [Message] = []
        engine.transport.sendObserver = { msg, _ in sent.append(msg) }
        let secret = "ghp_" + String(repeating: "A1b2C3d4", count: 5)
        XCTAssertNotNil(SecretGuard.assess(secret))
        let snap = ClipSnapshot(parts: [.text: Data(secret.utf8)])
        engine.watcher.onLocalCopy?(snap, snap.hash)
        XCTAssertNotNil(engine.heldSecret)

        t += 700
        engine.releaseHeldSecret()
        let clip = try XCTUnwrap(sent.first { $0.type == .clip }, "released clip was sent")
        XCTAssertLessThanOrEqual(t - clip.timestamp, 600)
        engine.deleteHistory(hash: snap.hash)
    }

    /// Review round 2: a peer file clip that could not be written left the
    /// engine believing it was on the clipboard, so deleting it later wiped
    /// the unrelated content the user still had there.
    func testUnwrittenFileClipIsNotTreatedAsTheClipboard() throws {
        let engine = makeEngine()
        let blocker = FileManager.default.temporaryDirectory
            .appendingPathComponent("tandemclip-blocker-\(UUID().uuidString)")
        try Data().write(to: blocker)                // a file where the cache dir should be
        addTeardownBlock { try? FileManager.default.removeItem(at: blocker) }
        engine.watcher.receivedRoot = blocker

        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("my own copy", forType: .string)

        let snap = ClipSnapshot(parts: [:], files: [ClipFile(name: "a.bin", data: Data([1, 2, 3]))])
        var m = Message(type: .clip, deviceID: "d-test-peer", deviceName: "TestPeer")
        m.timestamp = t; m.hash = snap.hash; m.parts = snap.wireParts; m.files = snap.wireFiles
        peer.sign(&m)
        deliver(engine, m)
        XCTAssertTrue(engine.history.contains { $0.hash == snap.hash }, "the clip arrived")
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "my own copy")

        engine.deleteHistory(hash: snap.hash)
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "my own copy",
                       "deleting the unwritten clip leaves the user's clipboard alone")
    }

    /// Correctness F12: a pull whose reply is dropped must not leave a
    /// "reveal in Finder" armed for the peer's next, unrelated file clip.
    func testDroppedPullReplyDoesNotRevealLaterFileClip() {
        let engine = makeEngine()
        var revealed: [[URL]] = []
        engine.revealFiles = { revealed.append($0) }

        // We already hold the peer's current clip (as if applied earlier).
        let current = ClipSnapshot(parts: [.text: Data("already here".utf8)])
        var m1 = Message(type: .clip, deviceID: "d-test-peer", deviceName: "TestPeer")
        m1.timestamp = t; m1.hash = current.hash; m1.parts = current.wireParts
        peer.sign(&m1)
        deliver(engine, m1)

        engine.pull(from: "d-test-peer")
        // The reply is the same clip → dropped as already seen.
        t += 1
        var m2 = m1; m2.timestamp = t; peer.sign(&m2)
        deliver(engine, m2)

        // Much later the peer copies an unrelated file; Mirror applies it.
        t += 60
        let file = ClipSnapshot(parts: [:], files: [ClipFile(name: "report.pdf", data: Data([1, 2, 3]))])
        var m3 = Message(type: .clip, deviceID: "d-test-peer", deviceName: "TestPeer")
        m3.timestamp = t; m3.hash = file.hash; m3.parts = file.wireParts; m3.files = file.wireFiles
        peer.sign(&m3)
        deliver(engine, m3)

        XCTAssertTrue(engine.history.contains { $0.hash == file.hash }, "file clip applied")
        XCTAssertTrue(revealed.isEmpty, "no Finder window for a clip nobody pulled")
        engine.deleteHistory(hash: file.hash)
        engine.deleteHistory(hash: current.hash)
    }
}
