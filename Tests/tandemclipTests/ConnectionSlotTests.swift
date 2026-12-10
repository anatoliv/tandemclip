import XCTest
@testable import tandemclip

/// An unpaired LAN host can open TCP connections without ever finishing the
/// PSK-TLS handshake. Those must neither live forever nor fill every slot.
final class ConnectionSlotTests: XCTestCase {
    func testUnidentifiedInboundConnectionExpiresAtDeadline() {
        // Inbound connections used to have no start time at all, so nothing
        // ever expired them. Every connection now has one.
        let started: [Int: Double] = [1: 100, 2: 100, 3: 110]
        let expired = Set(Transport.expiredUnidentified(startedAt: started, identified: [2],
                                                        now: 115, deadline: 15))
        XCTAssertEqual(expired, [1], "unidentified + past deadline expires; identified or young stays")
    }

    private typealias P = Transport.PendingInbound<Int>

    func testFreshInboundIsAdmittedWithoutEviction() {
        let d = Transport.inboundAdmission(pending: [P(id: 1, host: "a", started: 1)], host: "b",
                                           total: 3, maxTotal: 16, maxPending: 4, maxPerHost: 2, now: 100)
        XCTAssertTrue(d.admit)
        XCTAssertNil(d.evict)
    }

    /// Review round 2: a full pending pool used to refuse every newcomer, so
    /// four idle sockets kept real peers from reconnecting.
    func testFullPendingPoolEvictsOldestInsteadOfRefusing() {
        let pending = [P(id: 1, host: "a", started: 5), P(id: 2, host: "b", started: 1),
                       P(id: 3, host: "c", started: 3), P(id: 4, host: "d", started: 4)]
        let d = Transport.inboundAdmission(pending: pending, host: "peer", total: 4,
                                           maxTotal: 16, maxPending: 4, maxPerHost: 2, now: 100)
        XCTAssertTrue(d.admit, "the newcomer gets a slot")
        XCTAssertEqual(d.evict, 2, "the oldest pending connection makes room")
    }

    /// Review round 2 (Opus): a LAN host advertising many fake services that
    /// stall TLS made this Mac dial all of them and fill every slot.
    func testFakeAdvertsGetOnlyAFewDialSlots() {
        var visible = ["k-peer": "d-trusted"]
        for i in 0..<20 { visible["k-fake\(i)"] = "fake-\(i)" }
        let plan = Transport.dialPlan(visible: visible, active: [], trusted: ["d-trusted"], maxUntrusted: 4)
        XCTAssertEqual(plan.first, "k-peer", "trusted Macs are dialed first")
        XCTAssertEqual(plan.count, 5, "plus at most 4 others")

        let busy = Set((0..<4).map { "k-fake\($0)" })
        let later = Transport.dialPlan(visible: visible, active: busy, trusted: ["d-trusted"], maxUntrusted: 4)
        XCTAssertEqual(later, ["k-peer"], "with 4 untrusted dials in flight, only trusted ones start")
    }

    func testTrustedAdvertsSurviveTheVisibleCut() {
        var results = (0..<40).map { (key: "k\($0)", name: "fake-\($0)") }
        results.append((key: "k-peer", name: "d-trusted"))
        let kept = Transport.rankVisible(results, trusted: ["d-trusted"], limit: 32)
        XCTAssertEqual(kept.count, 32)
        XCTAssertTrue(kept.contains("k-peer"))
    }

    /// A Mac awaiting approval is usually the oldest pending entry; a burst of
    /// redials after wake must evict idle unidentified sockets first.
    func testUnidentifiedAreEvictedBeforeAMacAwaitingApproval() {
        let pending = [P(id: 1, host: "new-mac", started: 1, identified: true),
                       P(id: 2, host: "b", started: 2), P(id: 3, host: "c", started: 3),
                       P(id: 4, host: "d", started: 4)]
        let d = Transport.inboundAdmission(pending: pending, host: "peer", total: 4,
                                           maxTotal: 16, maxPending: 4, maxPerHost: 2, now: 100)
        XCTAssertEqual(d.evict, 2)
    }

    /// Review round 3 (Opus): with unidentified-first eviction, a Mac that
    /// knows the pairing code could reconnect and evict a real peer before its
    /// hello arrived. A connection inside its grace is evicted last.
    func testJustConnectedPeerIsNotEvictedBeforeItsHello() {
        let pending = [P(id: 1, host: "a1", started: 90, identified: true),
                       P(id: 2, host: "a2", started: 91, identified: true),
                       P(id: 3, host: "a2", started: 92, identified: true),
                       P(id: 4, host: "peer", started: 99.5)]
        let d = Transport.inboundAdmission(pending: pending, host: "a1", total: 4,
                                           maxTotal: 16, maxPending: 4, maxPerHost: 2, now: 100)
        XCTAssertTrue(d.admit)
        XCTAssertEqual(d.evict, 1, "an attacker connection goes, not the peer still in its grace")
    }

    func testFakeAdvertsCannotStarveANewMacByNameOrder() {
        var visible = ["k-new-mac": "zzz-new-mac"]
        for i in 0..<4 { visible["k-fake\(i)"] = "aaa-fake-\(i)" }
        let dialedNewMac = (0..<200).contains { _ in
            Transport.dialPlan(visible: visible, active: [], trusted: [], maxUntrusted: 4).contains("k-new-mac")
        }
        XCTAssertTrue(dialedNewMac, "a name that sorts last still gets dialed")
    }

    func testOneAddressOnlyEvictsItsOwnConnections() {
        let pending = [P(id: 1, host: "peer", started: 1), P(id: 2, host: "lan-host", started: 2),
                       P(id: 3, host: "lan-host", started: 3)]
        let d = Transport.inboundAdmission(pending: pending, host: "lan-host", total: 3,
                                           maxTotal: 16, maxPending: 4, maxPerHost: 2, now: 100)
        XCTAssertTrue(d.admit)
        XCTAssertEqual(d.evict, 2, "a host at its share replaces its own oldest, not the peer's")
    }

    func testAllSlotsTrustedRefusesNewcomer() {
        let d = Transport.inboundAdmission(pending: [P](), host: "x", total: 16,
                                           maxTotal: 16, maxPending: 4, maxPerHost: 2, now: 100)
        XCTAssertFalse(d.admit)
        XCTAssertNil(d.evict)
    }

    func testEveryTotalSlotTakenStillEvictsAPendingOne() {
        let d = Transport.inboundAdmission(pending: [P(id: 7, host: "a", started: 1)], host: "b",
                                           total: 16, maxTotal: 16, maxPending: 4, maxPerHost: 2, now: 100)
        XCTAssertTrue(d.admit)
        XCTAssertEqual(d.evict, 7)
    }

    /// Review round 2: one-way trust while pairing. The other Mac approved us
    /// and sends clips; those frames used to cancel the connection.
    func testOversizeFrameFromIdentifiedUntrustedMacIsSkipped() {
        XCTAssertEqual(Transport.frameAction(length: 1_400_000, identified: true, trusted: false,
                                             maxClipBytes: 5_000_000), .discard)
        XCTAssertEqual(Transport.frameAction(length: 1_400_000, identified: false, trusted: false,
                                             maxClipBytes: 5_000_000), .cancel,
                       "before a hello, large frames still end the connection")
        XCTAssertEqual(Transport.frameAction(length: 60_000_000, identified: true, trusted: false,
                                             maxClipBytes: 5_000_000), .cancel,
                       "past the trusted cap, nothing is read")
        XCTAssertEqual(Transport.frameAction(length: 1_400_000, identified: true, trusted: true,
                                             maxClipBytes: 5_000_000), .read)
        XCTAssertEqual(Transport.frameAction(length: 0, identified: true, trusted: true,
                                             maxClipBytes: 5_000_000), .cancel)
    }
}
