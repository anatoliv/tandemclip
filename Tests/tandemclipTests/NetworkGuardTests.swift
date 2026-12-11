import XCTest
@testable import tandemclip

/// Gap 7: which networks sync may run on.
@MainActor
final class NetworkGuardTests: XCTestCase {
    private let hidden = "<redacted>"

    override func tearDown() async throws {
        NetworkGuard.invalidateSSIDCache()
        try await super.tearDown()
    }

    func testDecisionTable() {
        struct Case { let ssid: String?; let allowed: [String]; let failOpen: Bool; let expected: Bool; let why: String }
        for c in [
            Case(ssid: "Home", allowed: ["Home"], failOpen: false, expected: true, why: "listed"),
            Case(ssid: "Cafe", allowed: ["Home"], failOpen: false, expected: false, why: "not listed"),
            Case(ssid: "Cafe", allowed: ["Home"], failOpen: true, expected: false, why: "readable and not listed"),
            Case(ssid: "Home", allowed: [], failOpen: false, expected: false, why: "empty list"),
            Case(ssid: nil, allowed: [], failOpen: true, expected: false, why: "empty list, opted in"),
            Case(ssid: hidden, allowed: [], failOpen: true, expected: false, why: "empty list, hidden, opted in"),
            Case(ssid: "<Home>", allowed: [hidden], failOpen: true, expected: false, why: "a real name in brackets"),
            Case(ssid: "<Home>", allowed: ["<Home>"], failOpen: false, expected: true, why: "a real name in brackets, listed"),
            Case(ssid: nil, allowed: ["Home"], failOpen: false, expected: false, why: "Ethernet or VPN"),
            Case(ssid: nil, allowed: ["Home"], failOpen: true, expected: true, why: "unverifiable, opted in"),
            Case(ssid: "", allowed: ["Home"], failOpen: false, expected: false, why: "empty name"),
            // Location permission lost: the name is hidden, so unverifiable.
            Case(ssid: hidden, allowed: ["Home"], failOpen: false, expected: false, why: "hidden name"),
            Case(ssid: hidden, allowed: ["Home"], failOpen: true, expected: true, why: "hidden name, opted in"),
            // Lists made by 0.25.7 and earlier keep working.
            Case(ssid: hidden, allowed: [hidden], failOpen: false, expected: true, why: "legacy placeholder entry"),
            Case(ssid: "Cafe", allowed: [hidden], failOpen: false, expected: false, why: "placeholder is not a wildcard"),
            Case(ssid: nil, allowed: [hidden], failOpen: false, expected: false, why: "placeholder doesn't cover Ethernet"),
        ] {
            XCTAssertEqual(NetworkGuard.syncAllowed(ssid: c.ssid, allowed: c.allowed, failOpen: c.failOpen),
                           c.expected, c.why)
        }
    }

    func testAllowlistOffAllowsEverything() {
        let config = Config.isolated()
        config.networkAllowlistEnabled = false
        NetworkGuard.invalidateSSIDCache()
        _ = NetworkGuard.cachedSSID(now: Date().timeIntervalSince1970) { "Cafe" }
        XCTAssertTrue(NetworkGuard.syncAllowed(config))
        config.networkAllowlistEnabled = true
        XCTAssertFalse(NetworkGuard.syncAllowed(config))
    }

    /// "Add current network" must not list a placeholder that matches every
    /// hidden network.
    func testAddCurrentNetworkRefusesAHiddenName() {
        let config = Config.isolated()
        let model = SettingsModel(config: config, engine: .isolated(config: config))
        NetworkGuard.invalidateSSIDCache()
        _ = NetworkGuard.cachedSSID(now: Date().timeIntervalSince1970) { self.hidden }
        model.addCurrentSSID()
        XCTAssertEqual(config.allowedSSIDs, [])
        XCTAssertEqual(model.ssidHint, SettingsModel.hiddenNetworkHint)

        model.newSSID = hidden
        model.addSSIDManually()
        XCTAssertEqual(config.allowedSSIDs, [])

        NetworkGuard.invalidateSSIDCache()
        _ = NetworkGuard.cachedSSID(now: Date().timeIntervalSince1970) { "Home" }
        model.addCurrentSSID()
        XCTAssertEqual(config.allowedSSIDs, ["Home"], "positive twin")
    }
}
