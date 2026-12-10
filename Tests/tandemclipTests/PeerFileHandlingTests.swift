import XCTest
import AppKit
@testable import tandemclip

/// Peer-supplied file names and bytes on their way to disk: preview staging,
/// Save to Downloads / AirDrop staging, and same-name files in one clip.
final class PeerFileHandlingTests: XCTestCase {
    private var tmp: URL!

    override func setUp() async throws {
        try await super.setUp()
        tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("tandemclip-files-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tmp)
        try await super.tearDown()
    }

    private func quarantine(_ url: URL) -> String? {
        let size = getxattr(url.path, "com.apple.quarantine", nil, 0, 0, 0)
        guard size > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: size + 1)
        _ = getxattr(url.path, "com.apple.quarantine", &buf, size, 0, 0)
        return String(cString: buf)
    }

    /// Security F5 / correctness F17: preview staging used the raw peer file
    /// name, so `x/../../victim` wrote and then deleted outside the staging dir.
    @MainActor
    func testPreviewStagingCannotEscapeStagingDir() async throws {
        let stage = FileManager.default.temporaryDirectory.appendingPathComponent("tandemclip-previews")
        let hash = String(repeating: "c", count: 64)
        let hop = stage.appendingPathComponent("\(hash.prefix(12))-x", isDirectory: true)
        try FileManager.default.createDirectory(at: hop, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: hop) }
        let victimName = "tandemclip-victim-\(UUID().uuidString)"
        let victim = FileManager.default.temporaryDirectory.appendingPathComponent(victimName)
        try Data("precious".utf8).write(to: victim)
        defer { try? FileManager.default.removeItem(at: victim) }

        let snap = ClipSnapshot(parts: [:], files: [ClipFile(name: "x/../../\(victimName)", data: Data([1, 2, 3]))])
        let item = HistoryItem(snapshot: snap, hash: hash, timestamp: 0, label: "x", source: "Peer")
        _ = await PreviewThumbnailer.shared.preview(for: item)

        XCTAssertEqual(try? String(contentsOf: victim, encoding: .utf8), "precious",
                       "staging must stay inside tandemclip-previews")
    }

    /// Security F6: files leaving the app (AirDrop / drag-out staging) carry
    /// the quarantine attribute so Gatekeeper still checks them on open.
    func testAirDropStagedFilesAreQuarantined() {
        let snap = ClipSnapshot(parts: [:], files: [ClipFile(name: "Invoice.command", data: Data("echo hi".utf8))])
        let item = HistoryItem(snapshot: snap, hash: snap.hash, timestamp: 0, label: "Invoice", source: "Peer")
        let urls = AirDropPayload.urls(for: item, in: tmp)
        XCTAssertEqual(urls.count, 1)
        XCTAssertNotNil(urls.first.flatMap(quarantine), "peer file must keep com.apple.quarantine")
    }

    /// Correctness F8: two files with one basename in a clip overwrote each
    /// other on the receiving Mac.
    @MainActor
    func testSameBasenameFilesBothSurvive() throws {
        let watcher = ClipboardWatcher()
        watcher.receivedRoot = tmp
        let snap = ClipSnapshot(parts: [:], files: [
            ClipFile(name: "a/report.pdf", data: Data("first".utf8)),
            ClipFile(name: "b/report.pdf", data: Data("second".utf8)),
        ])
        let saved = (NSPasteboard.general.pasteboardItems ?? []).map { item -> NSPasteboardItem in
            let copy = NSPasteboardItem()
            for t in item.types { if let d = item.data(forType: t) { copy.setData(d, forType: t) } }
            return copy
        }
        defer {
            NSPasteboard.general.clearContents()
            if !saved.isEmpty { NSPasteboard.general.writeObjects(saved) }
        }
        let urls = watcher.write(snap)
        XCTAssertEqual(Set(urls).count, 2, "each file gets its own path")
        let contents = Set(urls.compactMap { try? String(contentsOf: $0, encoding: .utf8) })
        XCTAssertEqual(contents, ["first", "second"])
        for url in urls { XCTAssertNotNil(quarantine(url)) }
    }

    /// APFS treats NFC and NFD spellings as one name. Swift String equality is
    /// canonical, so the case-folded set already keeps them apart.
    func testUnicodeEquivalentNamesGetDistinctPaths() {
        var used = Set<String>()
        let nfc = PeerFileName.unique("caf\u{E9}.txt", avoiding: &used)
        let nfd = PeerFileName.unique("cafe\u{301}.txt", avoiding: &used)
        XCTAssertNotEqual(nfc.precomposedStringWithCanonicalMapping,
                          nfd.precomposedStringWithCanonicalMapping)
    }

    func testAirDropSameBasenameFilesBothSurvive() {
        let snap = ClipSnapshot(parts: [:], files: [
            ClipFile(name: "a/report.pdf", data: Data("first".utf8)),
            ClipFile(name: "b/report.pdf", data: Data("second".utf8)),
        ])
        let item = HistoryItem(snapshot: snap, hash: snap.hash, timestamp: 0, label: "r", source: "Peer")
        let urls = AirDropPayload.urls(for: item, in: tmp)
        XCTAssertEqual(Set(urls).count, 2)
    }

    /// Info: supporter links from tandemclip.com open via the system handler,
    /// so only https links are kept.
    func testSupporterLinksMustBeHTTPS() throws {
        let json = #"[{"name":"A","url":"https://example.com"},{"name":"B","url":"file:///etc/passwd"},{"name":"C","url":"javascript:alert(1)"},{"name":"D"}]"#
        let list = try JSONDecoder().decode([TandemSupporter].self, from: Data(json.utf8))
        XCTAssertEqual(list.map(\.name), ["A", "B", "C", "D"])
        XCTAssertNotNil(list[0].url)
        XCTAssertNil(list[1].url)
        XCTAssertNil(list[2].url)
        XCTAssertNil(list[3].url)
    }

    /// Security F6: Save to Downloads wrote peer files without quarantine.
    func testSaveToDownloadsQuarantinesFiles() {
        let previous = QuickAction.downloadsDirectory
        QuickAction.downloadsDirectory = { [tmp] in tmp }
        defer { QuickAction.downloadsDirectory = previous }
        let snap = ClipSnapshot(parts: [:], files: [ClipFile(name: "Invoice.command", data: Data("echo".utf8))])
        let item = HistoryItem(snapshot: snap, hash: snap.hash, timestamp: 0, label: "Invoice", source: "Peer")
        let save = QuickAction.detect(for: item, ocrText: nil).first { $0.kind == .saveToDownloads }
        _ = save?.perform(on: item)
        let dest = tmp.appendingPathComponent("Invoice.command")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dest.path))
        XCTAssertNotNil(quarantine(dest))
    }

    func testStagingNameKeepsOnlyASafeExtension() {
        XCTAssertTrue(PreviewThumbnailer.stagingName(for: "x/../../evil.pdf").hasSuffix(".pdf"))
        XCTAssertFalse(PreviewThumbnailer.stagingName(for: "a/../../b").contains("/"))
        XCTAssertFalse(PreviewThumbnailer.stagingName(for: "weird.p/df").contains("/"))
    }
}
