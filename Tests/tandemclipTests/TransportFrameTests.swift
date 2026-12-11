import XCTest
import CryptoKit
import Network
@testable import tandemclip

/// Gap 1: what Transport does with each frame, before SyncEngine sees it.
@MainActor
final class TransportFrameTests: XCTestCase {
    private let me = "d-me"
    private let binding = Data(repeating: 0x42, count: 32)
    private let peer = TestPeer(id: "d-peer", name: "Peer")
    private var peerInfo: PeerConnectionInfo {
        PeerConnectionInfo(id: peer.id, name: peer.name, publicKey: peer.identity.publicKeyBase64)
    }

    private func judge(_ msg: Message, known: PeerConnectionInfo? = nil, trusted: [TestPeer] = []) -> String {
        describe(Transport.judge(try! JSONEncoder().encode(msg), ownID: me, peer: known, binding: binding) { id, key in
            trusted.contains { $0.id == id && $0.identity.publicKeyBase64 == key }
        })
    }

    private func describe(_ v: Transport.FrameVerdict) -> String {
        switch v {
        case .cancel: return "cancel"
        case .skip: return "skip"
        case let .incompatible(p): return "incompatible \(p.name) \(p.isNewer ? "newer" : "older")"
        case let .identify(p): return "identify \(p.id)"
        case let .deliver(m, _): return "deliver \(m.type.rawValue) from \(m.deviceID)"
        }
    }

    private func hello(_ p: TestPeer? = nil, binding b: Data? = nil) -> Message {
        (p ?? peer).message(.announce) { $0.channelBinding = (b ?? self.binding).base64EncodedString() }
    }

    func testFirstFrameMustBeAnIdentityHello() {
        XCTAssertEqual(judge(hello()), "identify d-peer")
        XCTAssertEqual(judge(hello(), trusted: [peer]), "identify d-peer")
        XCTAssertEqual(judge(peer.clip("x"), trusted: [peer]), "cancel", "content before identity")
        XCTAssertEqual(judge(peer.message(.request), trusted: [peer]), "cancel")
        XCTAssertEqual(judge(peer.message(.announce), trusted: [peer]), "cancel", "no channel binding")
        XCTAssertEqual(judge(hello(binding: Data(repeating: 1, count: 32)), trusted: [peer]), "cancel",
                       "a hello captured on another connection")
    }

    func testUnsignedAndTamperedFramesEndTheConnection() {
        var unsigned = Message(type: .clip, deviceID: peer.id, deviceName: peer.name)
        unsigned.text = "x"
        XCTAssertEqual(judge(unsigned, known: peerInfo, trusted: [peer]), "cancel")
        var tampered = peer.clip("original")
        tampered.hash = String(repeating: "0", count: 64)
        XCTAssertEqual(judge(tampered, known: peerInfo, trusted: [peer]), "cancel")
    }

    func testOnlyTrustedMacsAreDelivered() {
        XCTAssertEqual(judge(peer.clip("x"), known: peerInfo, trusted: [peer]), "deliver clip from d-peer")
        XCTAssertEqual(judge(peer.clip("x"), known: peerInfo), "skip", "not trusted")
        let sameIDOtherKey = TestPeer(id: peer.id)
        XCTAssertEqual(judge(peer.clip("x"), known: peerInfo, trusted: [sameIDOtherKey]), "skip", "trusted ID, wrong key")
    }

    func testRelayedGossipNeedsBothMacsTrusted() {
        let origin = TestPeer(id: "d-origin")
        XCTAssertEqual(judge(origin.clip("x"), known: peerInfo, trusted: [peer, origin]), "deliver clip from d-origin")
        XCTAssertEqual(judge(origin.clip("x"), known: peerInfo, trusted: [peer]), "skip", "origin not trusted")
        XCTAssertEqual(judge(origin.clip("x"), known: peerInfo, trusted: [origin]), "skip", "carrier not trusted")
    }

    func testAnnounceCannotRenameAConnection() {
        let other = TestPeer(id: "d-other")
        XCTAssertEqual(judge(other.message(.announce), known: peerInfo, trusted: [peer, other]), "cancel")
        XCTAssertEqual(judge(peer.message(.announce), known: peerInfo, trusted: [peer]), "deliver announce from d-peer")
    }

    func testOwnFramesEndALoopbackButNotAGossipEcho() {
        let mine = TestPeer(id: me)
        XCTAssertEqual(judge(hello(mine)), "cancel")
        XCTAssertEqual(judge(mine.clip("x"), known: peerInfo, trusted: [peer]), "skip")
    }

    func testUndecodableFrameIsSkipped() {
        for body in [Data("not json".utf8), Data(#"{"version":3,"type":"hologram","deviceID":"d-peer","deviceName":"P"}"#.utf8)] {
            XCTAssertEqual(describe(Transport.judge(body, ownID: me, peer: peerInfo, binding: binding) { _, _ in true }), "skip")
        }
    }

    // MARK: Version mismatch

    func testOtherProtocolVersionsAreReported() {
        func verdict(_ json: String, known: PeerConnectionInfo? = nil) -> String {
            describe(Transport.judge(Data(json.utf8), ownID: me, peer: known, binding: binding) { _, _ in true })
        }
        XCTAssertEqual(verdict(#"{"version":2,"type":"announce","deviceID":"d-x","deviceName":"Old Mac"}"#),
                       "incompatible Old Mac older")
        // A future format that doesn't decode as ours still says its version.
        XCTAssertEqual(verdict(#"{"version":9,"type":"hologram","deviceID":"d-x","deviceName":"New Mac"}"#),
                       "incompatible New Mac newer")
        XCTAssertEqual(verdict(#"{"version":2,"type":"announce","deviceID":"d-peer","deviceName":"P"}"#, known: peerInfo),
                       "cancel", "already identified at our version")
    }

    func testIncompatibleNameIsSafeToShow() {
        let long = IncompatiblePeer(FrameHeader(version: 2, deviceID: "d", deviceName: "a\nb" + String(repeating: "x", count: 200)))
        XCTAssertEqual(long.name.count, 40)
        XCTAssertFalse(long.name.contains("\n"))
        XCTAssertEqual(IncompatiblePeer(FrameHeader(version: 2, deviceID: "d", deviceName: "")).name, "A Mac")
        let marks = "e" + String(repeating: "\u{301}", count: 10_000)
        XCTAssertLessThanOrEqual(IncompatiblePeer(FrameHeader(version: 2, deviceID: "d", deviceName: marks)).name.unicodeScalars.count, 40)
    }

    func testEngineListsIncompatibleMacsUntilTheyConnect() {
        let engine = SyncEngine.isolated()
        _ = TestPeer(id: "d-x", trustedBy: engine)
        var refreshes = 0
        engine.onStatusChange = { refreshes += 1 }
        let old = IncompatiblePeer(FrameHeader(version: 2, deviceID: "d-x", deviceName: "Old Mac"))
        engine.transport.onIncompatiblePeer?(old)
        engine.transport.onIncompatiblePeer?(old)   // it re-dials every few seconds
        XCTAssertEqual(engine.incompatiblePeers["d-x"], old)
        XCTAssertEqual(refreshes, 1)
        XCTAssertEqual(MenuBarController.incompatibleTitle(old), "⚠︎ Update TandemClip on Old Mac to sync with it")

        engine.transport.onIncompatiblePeer?(IncompatiblePeer(FrameHeader(version: 9, deviceID: "d-stranger", deviceName: "Read me")))
        XCTAssertNil(engine.incompatiblePeers["d-stranger"], "only a Mac the user approved gets a menu line")

        engine.transport.onConnectedPeersChanged?(["d-x": PeerConnectionInfo(id: "d-x", name: "Old Mac", publicKey: nil)])
        XCTAssertNil(engine.incompatiblePeers["d-x"], "it updated and connected")
        engine.transport.onIncompatiblePeer?(old)
        XCTAssertNil(engine.incompatiblePeers["d-x"], "an impostor can't speak for a connected Mac")
        engine.transport.onConnectedPeersChanged?([:])
        engine.transport.onIncompatiblePeer?(old)
        XCTAssertNotNil(engine.incompatiblePeers["d-x"])
        engine.trustedDevicesChanged()
        XCTAssertTrue(engine.incompatiblePeers.isEmpty)
    }

    // MARK: Frame rate

    func testFrameFloodIsRefused() {
        var times: [Double] = []
        for _ in 0..<200 { XCTAssertTrue(Transport.admitFrame(&times, now: 100, window: 10, max: 200)) }
        XCTAssertFalse(Transport.admitFrame(&times, now: 105, window: 10, max: 200), "the 201st within 10 s")
        XCTAssertTrue(Transport.admitFrame(&times, now: 111, window: 10, max: 200), "the window moved on")
    }

    func testFrameAllowanceCoversTheLargestClipSetting() {
        XCTAssertEqual(Transport.maxInboundFrames(maxClipBytes: 5_000_000, trusted: true), 200)
        XCTAssertGreaterThanOrEqual(Transport.maxInboundFrames(maxClipBytes: 100_000_000, trusted: true), 2 * ClipChunker.maxSlices)
        XCTAssertEqual(Transport.maxInboundFrames(maxClipBytes: 100_000_000, trusted: false), 200)
    }

    // MARK: TLS

    func testTLSFloor() {
        XCTAssertTrue(Transport.isAcceptableTLS(.TLSv12))
        XCTAssertTrue(Transport.isAcceptableTLS(.TLSv13))
        XCTAssertFalse(Transport.isAcceptableTLS(tls_protocol_version_t(rawValue: 0x0302)), "TLS 1.1")
        XCTAssertFalse(Transport.isAcceptableTLS(tls_protocol_version_t(rawValue: 0xfefd)), "DTLS 1.2 sorts above TLS")
        XCTAssertFalse(Transport.isAcceptableTLS(nil))
    }

    /// Real sockets on this Mac's loopback: no Bonjour, so no other Mac sees it.
    private func parameters(_ code: String) -> NWParameters {
        Transport(config: .isolated(environment: ["TANDEMCLIP_PAIRING_CODE": code])).tlsParameters()
    }

    /// What 0.25.7 and earlier ask for.
    private func oldParameters(_ code: String) -> NWParameters {
        let psk = Config.isolated(environment: ["TANDEMCLIP_PAIRING_CODE": code]).psk
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_add_pre_shared_key(
            tls.securityProtocolOptions,
            psk.withUnsafeBytes { DispatchData(bytes: $0) } as __DispatchData,
            Data("tandemclip".utf8).withUnsafeBytes { DispatchData(bytes: $0) } as __DispatchData)
        sec_protocol_options_append_tls_ciphersuite(tls.securityProtocolOptions, tls_ciphersuite_t(rawValue: 0x1301)!)
        return NWParameters(tls: tls)
    }

    private func connect(listen: NWParameters, dial: NWParameters) -> Held {
        let queue = DispatchQueue(label: "loopback")
        let listener = try! NWListener(using: listen, on: .any)
        let listening = expectation(description: "listening")
        let finished = expectation(description: "handshake finished")
        finished.assertForOverFulfill = false
        let held = Held()
        listener.newConnectionHandler = { conn in held.accepted = conn; conn.start(queue: queue) }
        listener.stateUpdateHandler = { if case .ready = $0 { listening.fulfill() } }
        listener.start(queue: queue)
        wait(for: [listening], timeout: 5)
        let conn = NWConnection(host: "127.0.0.1", port: listener.port!, using: dial)
        conn.stateUpdateHandler = { state in
            switch state {
            case .ready:
                held.version = Transport.negotiatedTLS(on: conn)
                held.suite = (conn.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata)
                    .map { sec_protocol_metadata_get_negotiated_tls_ciphersuite($0.securityProtocolMetadata).rawValue }
                finished.fulfill()
            case .failed, .waiting, .cancelled: finished.fulfill()
            default: break
            }
        }
        conn.start(queue: queue)
        wait(for: [finished], timeout: 20)
        conn.cancel(); held.accepted?.cancel(); listener.cancel()
        return held
    }

    private final class Held: @unchecked Sendable {
        var accepted: NWConnection?
        var version: tls_protocol_version_t?
        var suite: UInt16?
    }

    private let code = "K7QM-3PXF-ABCD"

    /// The pairing code must not be enough to decrypt recorded traffic, so
    /// the connection needs an ephemeral key exchange (ECDHE-PSK).
    func testSamePairingCodeConnectsWithForwardSecrecy() {
        let result = connect(listen: parameters(code), dial: parameters(code))
        XCTAssertTrue(Transport.isAcceptableTLS(result.version), "negotiated \(String(describing: result.version?.rawValue))")
        XCTAssertEqual(result.suite, 0xCCAC, "TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256")
    }

    func testMacsOnOlderReleasesStillConnect() {
        XCTAssertNotNil(connect(listen: parameters(code), dial: oldParameters(code)).version)
        XCTAssertNotNil(connect(listen: oldParameters(code), dial: parameters(code)).version)
    }

    func testDifferentPairingCodesNeverConnect() {
        XCTAssertNil(connect(listen: parameters(code), dial: parameters("K7QM-3PXF-ABCE")).version)
    }
}
