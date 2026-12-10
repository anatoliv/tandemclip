import XCTest
import AppKit
@testable import tandemclip

/// Low-severity findings from the 2026-12-09 reviews: pin persistence,
/// Keychain migration, Wi-Fi lookup cost, PSK fallback, failed file writes.
final class LowSeverityFixTests: XCTestCase {
    private var tmp: URL!

    override func setUp() async throws {
        try await super.setUp()
        tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("tandemclip-low-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tmp)
        try await super.tearDown()
    }

    /// Correctness F7: one failed load used to make the next save overwrite
    /// every pin with an empty list.
    func testUnreadablePinsFileIsPreserved() throws {
        let url = tmp.appendingPathComponent("pins.json")
        let original = Data(#"{"future-format": true}"#.utf8)
        try original.write(to: url)

        XCTAssertEqual(PinStore.load(from: url), [])
        PinStore.save([], to: url)   // what the engine does after the next pin/unpin

        let kept = try FileManager.default.contentsOfDirectory(atPath: tmp.path)
            .filter { $0.hasPrefix("pins.unreadable-") }
        XCTAssertEqual(kept.count, 1, "the unreadable file is kept aside")
        if let name = kept.first {
            XCTAssertEqual(try Data(contentsOf: tmp.appendingPathComponent(name)), original)
        }
    }

    func testMissingPinsFileLoadsEmptyWithoutSideFiles() throws {
        XCTAssertEqual(PinStore.load(from: tmp.appendingPathComponent("pins.json")), [])
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: tmp.path).isEmpty)
    }

    /// Correctness F11: the legacy copy was deleted even when the Keychain
    /// write failed, un-pairing the Mac on the next launch.
    func testLegacyPairingCodeKeptWhenKeychainWriteFails() throws {
        let suite = "tandemclip-test-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let legacy = Config.generateCode()
        defaults.set(legacy, forKey: "pairingCode")

        let code = Config.migrateLegacyPairingCode(legacy, defaults: defaults, store: { _ in false })
        XCTAssertEqual(code, Config.normalizedPairingCode(legacy))
        XCTAssertEqual(defaults.string(forKey: "pairingCode"), legacy, "kept for the next launch")

        _ = Config.migrateLegacyPairingCode(legacy, defaults: defaults, store: { _ in true })
        XCTAssertNil(defaults.string(forKey: "pairingCode"), "removed once safely in the Keychain")
    }

    /// Correctness F14: the SSID lookup (which can spawn ipconfig) ran on
    /// every inbound message and menu rebuild.
    func testSSIDLookupIsCachedBriefly() {
        NetworkGuard.invalidateSSIDCache()
        defer { NetworkGuard.invalidateSSIDCache() }
        var reads = 0
        let read: () -> String? = { reads += 1; return "HomeNet" }
        XCTAssertEqual(NetworkGuard.cachedSSID(now: 1000, read: read), "HomeNet")
        XCTAssertEqual(NetworkGuard.cachedSSID(now: 1002, read: read), "HomeNet")
        XCTAssertEqual(reads, 1)
        _ = NetworkGuard.cachedSSID(now: 1000 + NetworkGuard.ssidCacheTTL, read: read)
        XCTAssertEqual(reads, 2, "re-read after the TTL")
        NetworkGuard.invalidateSSIDCache()
        _ = NetworkGuard.cachedSSID(now: 1001 + NetworkGuard.ssidCacheTTL, read: read)
        XCTAssertEqual(reads, 3, "re-read after a path change")
    }

    /// Security F10: a failed derivation used to yield 32 zero bytes, a key
    /// anyone could use.
    func testFailedPSKDerivationIsNeverAKnownKey() {
        let a = Config.pskOrUnusable(status: -1, derived: [UInt8](repeating: 7, count: 32))
        let b = Config.pskOrUnusable(status: -1, derived: [UInt8](repeating: 7, count: 32))
        XCTAssertEqual(a.count, 32)
        XCTAssertNotEqual(a, Data(count: 32))
        XCTAssertNotEqual(a, b)
        XCTAssertEqual(Config.pskOrUnusable(status: 0, derived: [UInt8](repeating: 7, count: 32)),
                       Data(repeating: 7, count: 32))
    }

    /// Minor (correctness): a file clip whose files can't be written used to
    /// clear the clipboard and leave it empty.
    @MainActor
    func testFailedFileWriteLeavesClipboardAlone() throws {
        let saved = (NSPasteboard.general.pasteboardItems ?? []).map { item -> NSPasteboardItem in
            let copy = NSPasteboardItem()
            for t in item.types { if let d = item.data(forType: t) { copy.setData(d, forType: t) } }
            return copy
        }
        defer {
            NSPasteboard.general.clearContents()
            if !saved.isEmpty { NSPasteboard.general.writeObjects(saved) }
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("keep me", forType: .string)

        let blocker = tmp.appendingPathComponent("not-a-dir")
        try Data().write(to: blocker)                 // a file where the cache dir should be
        let watcher = ClipboardWatcher()
        watcher.receivedRoot = blocker
        let urls = watcher.write(ClipSnapshot(parts: [:], files: [ClipFile(name: "a.bin", data: Data([1]))]))

        XCTAssertTrue(urls.isEmpty)
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "keep me")
    }
}
