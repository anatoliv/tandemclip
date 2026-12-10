import XCTest
import AppKit
import CryptoKit
@testable import tandemclip

/// The inbound trust gate: who may write to this Mac's clipboard, delete its
/// history, or pull its clipboard. Every other engine test uses a trusted,
/// correctly keyed peer; these are the negative cases.
@MainActor
final class TrustGateTests: XCTestCase {
    private var savedItems: [NSPasteboardItem] = []
    private let identity = DeviceIdentity()
    private let keys = ["mode", "privacyHold", "secretGuardEnabled", "paused", "startPaused",
                        "role", "networkAllowlistEnabled"]
    private var saved: [String: Any] = [:]

    override func setUp() async throws {
        try await super.setUp()
        for k in keys { if let v = UserDefaults.standard.object(forKey: k) { saved[k] = v } }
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
        NSPasteboard.general.clearContents()
        if !savedItems.isEmpty { NSPasteboard.general.writeObjects(savedItems) }
        try await super.tearDown()
    }

    private func makeEngine(trust: [String: String]) -> SyncEngine {
        // A paused, send-only or off-network test Mac drops everything, which
        // would let the drop tests pass without reaching the trust gate.
        let d = UserDefaults.standard
        d.set(false, forKey: "paused"); d.set(false, forKey: "startPaused")
        d.set(Role.sendReceive.rawValue, forKey: "role"); d.set(false, forKey: "networkAllowlistEnabled")
        let engine = SyncEngine(config: Config())
        engine.config.historyEnabled = true
        engine.config.mode = .mirror
        UserDefaults.standard.set(false, forKey: "privacyHold")
        let previous = engine.config.trustedDevices
        var trusted = previous
        for (k, v) in trust { trusted[k] = v }
        engine.config.trustedDevices = trusted
        addTeardownBlock { @MainActor in engine.config.trustedDevices = previous }
        return engine
    }

    private func deliver(_ engine: SyncEngine, _ msg: Message, verified: Bool = true) {
        engine.transport.onMessage?(msg, verified ? DeviceIdentity.verifiedPublicKey(for: msg) : nil)
        let done = expectation(description: "main-queue delivery")
        DispatchQueue.main.async { done.fulfill() }
        wait(for: [done], timeout: 2)
    }

    private func clip(_ text: String, from id: String) -> (Message, String) {
        let snap = ClipSnapshot(parts: [.text: Data(text.utf8)])
        var m = Message(type: .clip, deviceID: id, deviceName: id)
        m.timestamp = Date().timeIntervalSince1970
        m.hash = snap.hash
        m.parts = snap.wireParts
        identity.sign(&m)
        return (m, snap.hash)
    }

    func testClipFromUntrustedDeviceIsDropped() {
        let engine = makeEngine(trust: [:])
        let (m, hash) = clip("stranger \(UUID())", from: "d-stranger")
        deliver(engine, m)
        XCTAssertFalse(engine.history.contains { $0.hash == hash })
    }

    func testTrustedIDWithDifferentKeyIsDropped() {
        let otherKey = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString()
        let engine = makeEngine(trust: ["d-peer": otherKey])
        let (m, hash) = clip("wrong key \(UUID())", from: "d-peer")
        deliver(engine, m)
        XCTAssertFalse(engine.history.contains { $0.hash == hash })
    }

    func testUnverifiedSignedMessageIsDropped() {
        let engine = makeEngine(trust: ["d-peer": identity.publicKeyBase64])
        let (m, hash) = clip("unverified \(UUID())", from: "d-peer")
        deliver(engine, m, verified: false)
        XCTAssertFalse(engine.history.contains { $0.hash == hash })
    }

    func testRevokedDeviceCanNoLongerDeleteOrPull() {
        let engine = makeEngine(trust: ["d-peer": identity.publicKeyBase64])
        var sent: [Message] = []
        engine.transport.sendObserver = { msg, _ in sent.append(msg) }
        let (m, hash) = clip("then revoked \(UUID())", from: "d-peer")
        deliver(engine, m)
        XCTAssertTrue(engine.history.contains { $0.hash == hash }, "applied while trusted")

        engine.config.revokeDevice("d-peer")
        engine.trustedDevicesChanged()
        sent.removeAll()

        var del = Message(type: .delete, deviceID: "d-peer", deviceName: "d-peer")
        del.timestamp = Date().timeIntervalSince1970
        del.hash = hash
        identity.sign(&del)
        deliver(engine, del)
        var req = Message(type: .request, deviceID: "d-peer", deviceName: "d-peer")
        req.timestamp = Date().timeIntervalSince1970
        identity.sign(&req)
        deliver(engine, req)

        XCTAssertTrue(engine.history.contains { $0.hash == hash }, "revoked delete ignored")
        XCTAssertFalse(sent.contains { $0.type == .clip || $0.type == .chunk }, "revoked pull not served")
        engine.deleteHistory(hash: hash)
    }

    /// Gap 9: an identical signed clip is applied once; re-delivering it
    /// after a newer clip must not roll the clipboard back.
    func testSameSignedClipAppliesOnce() {
        let engine = makeEngine(trust: ["d-peer": identity.publicKeyBase64])
        let (a, ha) = clip("A \(UUID())", from: "d-peer")
        let (b, hb) = clip("B \(UUID())", from: "d-peer")
        deliver(engine, a)
        deliver(engine, b)
        deliver(engine, a)   // captured frame replayed
        XCTAssertEqual(engine.history.first?.hash, hb, "the replay did not re-apply A")
        engine.deleteHistory(hash: ha)
        engine.deleteHistory(hash: hb)
    }

    /// Gap 3: a pull is answered to the requester only, and never with a clip
    /// Secret guard is holding.
    func testPullServedToRequesterButNeverForHeldSecret() {
        let engine = makeEngine(trust: ["d-peer": identity.publicKeyBase64])
        UserDefaults.standard.set(true, forKey: "secretGuardEnabled")
        var sent: [(Message, String?)] = []
        engine.transport.sendObserver = { sent.append(($0, $1)) }

        let plain = ClipSnapshot(parts: [.text: Data("plain \(UUID())".utf8)])
        engine.watcher.onLocalCopy?(plain, plain.hash)
        sent.removeAll()
        var req = Message(type: .request, deviceID: "d-peer", deviceName: "d-peer")
        req.timestamp = Date().timeIntervalSince1970
        identity.sign(&req)
        deliver(engine, req)
        let replies = sent.filter { $0.0.type == .clip }
        XCTAssertEqual(replies.count, 1)
        XCTAssertEqual(replies.first?.1, "d-peer", "addressed to the requester, not broadcast")

        let secret = ClipSnapshot(parts: [.text: Data(("ghp_" + String(repeating: "Z9y8X7w6", count: 5)).utf8)])
        engine.watcher.onLocalCopy?(secret, secret.hash)
        XCTAssertNotNil(engine.heldSecret)
        sent.removeAll()
        Thread.sleep(forTimeInterval: 1.05)   // past the 1 s per-device pull throttle
        var req2 = Message(type: .request, deviceID: "d-peer", deviceName: "d-peer")
        req2.timestamp = Date().timeIntervalSince1970
        identity.sign(&req2)
        deliver(engine, req2)
        XCTAssertFalse(sent.contains { $0.0.type == .clip || $0.0.type == .chunk })
        engine.deleteHistory(hash: plain.hash)
        engine.deleteHistory(hash: secret.hash)
    }
}

/// Gap 5: password-manager copies are never captured.
@MainActor
final class ConcealedCaptureTests: XCTestCase {
    func testMarkedPasteboardItemsAreNeverCaptured() {
        let saved = (NSPasteboard.general.pasteboardItems ?? []).map { item -> NSPasteboardItem in
            let copy = NSPasteboardItem()
            for t in item.types { if let d = item.data(forType: t) { copy.setData(d, forType: t) } }
            return copy
        }
        defer {
            NSPasteboard.general.clearContents()
            if !saved.isEmpty { NSPasteboard.general.writeObjects(saved) }
        }
        let watcher = ClipboardWatcher()
        var captured: [String] = []
        watcher.onLocalCopy = { snap, _ in captured.append(snap.plainText ?? "") }
        watcher.start()
        for marker in ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType",
                       "org.nspasteboard.AutoGeneratedType"] {
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString("hunter2-\(marker)", forType: .string)
            pb.setData(Data(), forType: NSPasteboard.PasteboardType(marker))
            RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        }
        XCTAssertTrue(captured.isEmpty, "marked items captured: \(captured)")

        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("ordinary copy", forType: .string)
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        XCTAssertEqual(captured, ["ordinary copy"], "positive twin: unmarked text is captured")
    }
}
