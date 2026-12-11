import XCTest
import AppKit
@testable import tandemclip

/// "Apply incoming clips automatically": in Manual mode, an incoming broadcast
/// lands on the clipboard without a pull when the option is on, and is ignored
/// (as before) when off. Engine-level via the transport callback; no network.
@MainActor
final class AutoApplyTests: XCTestCase {
    private var engine: SyncEngine!
    private let identity = DeviceIdentity.peer()

    override func setUp() async throws {
        try await super.setUp()
        engine = SyncEngine.isolated()
        engine.config.trustedDevices["d-test-peer"] = identity.publicKeyBase64
        engine.config.historyEnabled = true
        engine.config.mode = .manual
    }

    private func incomingClip(_ text: String) -> Message {
        var m = Message(type: .clip, deviceID: "d-test-peer", deviceName: "TestPeer")
        m.timestamp = Date().timeIntervalSince1970
        let snap = ClipSnapshot(parts: [.text: Data(text.utf8)])
        m.hash = snap.hash
        m.parts = snap.wireParts
        identity.sign(&m)
        return m
    }

    private func deliver(_ m: Message) {
        engine.transport.onMessage?(m, DeviceIdentity.verifiedPublicKey(for: m))
        let done = expectation(description: "main-queue delivery")
        DispatchQueue.main.async { done.fulfill() }
        wait(for: [done], timeout: 2)
    }

    func testManualModeIgnoresBroadcastByDefault() {
        engine.config.autoApplyIncoming = false
        deliver(incomingClip("unsolicited"))
        XCTAssertFalse(engine.history.contains { $0.label.contains("unsolicited") })
        XCTAssertNil(engine.lastSyncSource)
    }

    func testManualModeAppliesBroadcastWhenOptedIn() {
        engine.config.autoApplyIncoming = true
        deliver(incomingClip("auto landed"))
        XCTAssertTrue(engine.history.contains { $0.label.contains("auto landed") },
                      "broadcast should be applied without a pull")
        XCTAssertEqual(engine.lastSyncSource, "TestPeer")
        XCTAssertEqual(engine.pasteboard.string(forType: .string), "auto landed")
    }

    func testAutoApplyStillRejectsStaleClips() {
        engine.config.autoApplyIncoming = true
        var m = Message(type: .clip, deviceID: "d-test-peer", deviceName: "TestPeer")
        m.timestamp = Date().timeIntervalSince1970 - 3600   // replayed capture
        let snap = ClipSnapshot(parts: [.text: Data("stale".utf8)])
        m.hash = snap.hash
        m.parts = snap.wireParts
        identity.sign(&m)
        deliver(m)
        XCTAssertFalse(engine.history.contains { $0.label.contains("stale") })
    }
}
