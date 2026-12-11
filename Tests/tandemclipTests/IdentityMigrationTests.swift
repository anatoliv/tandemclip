import XCTest
@testable import tandemclip

/// Migration Assistant copies one Mac's device ID and signing key to another.
/// Two Macs with one ID each take the other for themselves and never sync, so
/// the copy has to take an identity of its own, and nothing else may.
@MainActor
final class IdentityMigrationTests: XCTestCase {
    override func setUp() async throws {
        try await super.setUp()
        KeychainStore.testStore = InMemoryKeychain()
    }

    func testSettingsCopiedToOtherHardwareGetANewIdentity() {
        let defaults = MemoryDefaults()
        let old = Config.isolated(defaults: defaults, hardwareFingerprint: "old-mac")
        old.trustedDevices = ["d-other": DeviceIdentity.peer().publicKeyBase64]
        XCTAssertFalse(old.identityResetNotice)

        let new = Config.isolated(defaults: defaults, hardwareFingerprint: "new-mac")
        XCTAssertNotEqual(new.deviceID, old.deviceID)
        XCTAssertNotEqual(new.identity.publicKeyBase64, old.identity.publicKeyBase64)
        XCTAssertTrue(new.identity.isAvailable)
        XCTAssertTrue(new.identityResetNotice, "the user has to approve this Mac again")
        XCTAssertEqual(new.trustedDevices, old.trustedDevices, "still trusts the Macs the user approved")

        // The old Mac can now be trusted from the new one, and is a peer.
        XCTAssertTrue(new.trustNewDevice(old.deviceID, publicKey: old.identity.publicKeyBase64))

        // Settled: the next launch changes nothing.
        let again = Config.isolated(defaults: defaults, hardwareFingerprint: "new-mac")
        XCTAssertEqual(again.deviceID, new.deviceID)
        XCTAssertEqual(again.identity.publicKeyBase64, new.identity.publicKeyBase64)
    }

    func testSameHardwareKeepsItsIdentity() {
        let defaults = MemoryDefaults()
        let first = Config.isolated(defaults: defaults, hardwareFingerprint: "mac")
        let second = Config.isolated(defaults: defaults, hardwareFingerprint: "mac")
        XCTAssertEqual(second.deviceID, first.deviceID)
        XCTAssertEqual(second.identity.publicKeyBase64, first.identity.publicKeyBase64)
        XCTAssertFalse(second.identityResetNotice)
    }

    /// Every Mac already in use updates into this: it must not be re-paired.
    func testUpdatingFromAVersionThatDidNotRecordHardwareKeepsTheIdentity() {
        let defaults = MemoryDefaults()
        defaults.set("d-existing", forKey: "deviceID")
        let config = Config.isolated(defaults: defaults, hardwareFingerprint: "mac")
        XCTAssertEqual(config.deviceID, "d-existing")
        XCTAssertFalse(config.identityResetNotice)
        // And from now on it is protected.
        XCTAssertNotEqual(Config.isolated(defaults: defaults, hardwareFingerprint: "other").deviceID, "d-existing")
    }

    func testUnreadableHardwareChangesNothing() {
        let defaults = MemoryDefaults()
        let first = Config.isolated(defaults: defaults, hardwareFingerprint: "mac")
        let second = Config.isolated(defaults: defaults, hardwareFingerprint: nil)
        XCTAssertEqual(second.deviceID, first.deviceID)
        XCTAssertFalse(second.identityResetNotice)
    }

    /// A new ID beside the old key would look like an impostor to every peer.
    func testKeychainRefusingTheNewKeyKeepsTheOldIdentityWhole() {
        let defaults = MemoryDefaults()
        let first = Config.isolated(defaults: defaults, hardwareFingerprint: "mac")
        KeychainStore.testStore?.refusesWrites = true
        let blocked = Config.isolated(defaults: defaults, hardwareFingerprint: "other")
        XCTAssertEqual(blocked.deviceID, first.deviceID)
        XCTAssertEqual(blocked.identity.publicKeyBase64, first.identity.publicKeyBase64)
        XCTAssertFalse(blocked.identityResetNotice)
        // Retried, and succeeds, next launch.
        KeychainStore.testStore?.refusesWrites = false
        XCTAssertNotEqual(Config.isolated(defaults: defaults, hardwareFingerprint: "other").deviceID, first.deviceID)
    }

    func testHardwareFingerprintIsAStableHash() throws {
        let a = try XCTUnwrap(HardwareIdentity.fingerprint())
        XCTAssertEqual(a, HardwareIdentity.fingerprint())
        XCTAssertTrue(SyncEngine.isValidClipHash(a), "64 hex digits, so never the raw hardware UUID")
    }
}

/// Gap 6: where the pairing code comes from, and that without one the network
/// stays down. An empty code derives a fixed key anyone could use.
@MainActor
final class PairingSecretTests: XCTestCase {
    override func setUp() async throws {
        try await super.setUp()
        KeychainStore.testStore = InMemoryKeychain()
    }

    override func tearDown() async throws {
        KeychainStore.testStore = InMemoryKeychain()
        try await super.tearDown()
    }

    func testUnreadableCodeIsNeverReplacedAndNetworkStaysDown() {
        KeychainStore.testStore?.readError["pairingCode"] = errSecInteractionNotAllowed
        let config = Config.isolated()
        XCTAssertEqual(config.pairingCode, "")
        XCTAssertFalse(config.canConnect)
        XCTAssertEqual(KeychainStore.testStore?.writes.contains("pairingCode"), false,
                       "overwriting it would un-pair this Mac")
        let engine = SyncEngine.isolated(config: config)
        engine.start()
        engine.resync()
        engine.reloadPairing()
        XCTAssertFalse(engine.transport.hasStarted)
    }

    func testUnreadableSigningKeyKeepsNetworkDown() {
        KeychainStore.testStore?.readError["identitySigningKey"] = errSecInteractionNotAllowed
        let config = Config.isolated()
        XCTAssertFalse(config.pairingCode.isEmpty)
        XCTAssertFalse(config.canConnect)
        let engine = SyncEngine.isolated(config: config)
        engine.start()
        XCTAssertFalse(engine.transport.hasStarted)
    }

    func testNewInstallCanConnect() {
        XCTAssertTrue(Config.isolated().canConnect, "positive twin")
    }

    func testWeakStoredCodeIsReplacedOnce() {
        KeychainStore.set("pairingCode", "AAAA-AAAA-AAAA")
        let first = Config.isolated().pairingCode
        XCTAssertTrue(Config.isAcceptablePairingCode(first))
        XCTAssertEqual(Config.isolated().pairingCode, first)
    }

    func testBootstrapFileIsUsedOnlyWhenPrivate() throws {
        let code = "K7QM-3PXF-ABCD"
        let url = TestFiles.directory("pairing-code.txt")
        func write(mode: Int) throws {
            try Data(code.utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        }
        try write(mode: 0o644)
        XCTAssertNotEqual(Config.isolated(bootstrapFile: url).pairingCode, code, "readable by others")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))

        try write(mode: 0o600)
        let link = TestFiles.directory("link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        XCTAssertNotEqual(Config.isolated(bootstrapFile: link).pairingCode, code, "a symlink")

        XCTAssertEqual(Config.isolated(bootstrapFile: url).pairingCode, code)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "used once, then deleted")
        XCTAssertEqual(KeychainStore.get("pairingCode"), code)
    }

    func testChangingTheCodeChangesTheKey() {
        let config = Config.isolated()
        let before = config.psk
        config.setPairingCode("K7QM-3PXF-ABCD")
        XCTAssertNotEqual(config.psk, before)
        XCTAssertEqual(KeychainStore.get("pairingCode"), "K7QM-3PXF-ABCD")
        config.setPairingCode("weak")
        XCTAssertEqual(config.pairingCode, "K7QM-3PXF-ABCD", "a weak code is refused")
    }
}
