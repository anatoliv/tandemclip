import XCTest
import AppKit
@testable import tandemclip

/// A file copy that can't travel whole says so, instead of looking complete.
@MainActor
final class SkippedFilesTests: XCTestCase {
    private var engine: SyncEngine!
    private var dir: URL!

    override func setUp() async throws {
        try await super.setUp()
        engine = .isolated()
        engine.config.maxClipBytes = 1_000
        engine.applyConfig()
        dir = TestFiles.directory("source")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        engine.watcher.start()
    }

    private func copyFiles(_ sizes: [(String, Int)]) throws {
        let urls = try sizes.map { name, size -> URL in
            let url = dir.appendingPathComponent(name)
            try Data(repeating: 1, count: size).write(to: url)
            return url
        }
        engine.pasteboard.clearContents()
        engine.pasteboard.writeObjects(urls as [NSURL])
        settle()
    }

    private func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.6)) }

    func testPartialFileCopyReportsWhatWasLeftOut() throws {
        try copyFiles([("small.bin", 10), ("huge.bin", 5_000)])
        XCTAssertEqual(engine.history.first?.snapshot.files.map(\.name), ["small.bin"], "the rest is still captured")
        XCTAssertEqual(engine.skippedFiles, 1)
        XCTAssertEqual(MenuBarController.skippedFilesTitle(1), "⚠︎ 1 copied file skipped: too large or unreadable")
        XCTAssertEqual(MenuBarController.skippedFilesTitle(2), "⚠︎ 2 copied files skipped: too large or unreadable")
    }

    func testFileCopyWithNothingThatFitsReportsIt() throws {
        try copyFiles([("huge.bin", 5_000), ("huger.bin", 6_000)])
        XCTAssertTrue(engine.history.isEmpty)
        XCTAssertEqual(engine.skippedFiles, 2)
    }

    func testCompleteFileCopyReportsNothing() throws {
        try copyFiles([("a.bin", 10), ("b.bin", 10)])
        XCTAssertEqual(engine.history.first?.snapshot.files.count, 2)
        XCTAssertEqual(engine.skippedFiles, 0)
    }

    func testReportClearsWhenTheClipboardMovesOn() throws {
        try copyFiles([("small.bin", 10), ("huge.bin", 5_000)])
        XCTAssertEqual(engine.skippedFiles, 1)
        engine.pasteboard.clearContents()
        engine.pasteboard.setString("next copy", forType: .string)
        settle()
        XCTAssertEqual(engine.skippedFiles, 0)

        // A copy that is never captured moves the clipboard on too.
        try copyFiles([("small.bin", 10), ("huge.bin", 5_000)])
        XCTAssertEqual(engine.skippedFiles, 1)
        engine.pasteboard.clearContents()
        engine.pasteboard.setString("password", forType: .string)
        engine.pasteboard.setString("", forType: .init("org.nspasteboard.ConcealedType"))
        settle()
        XCTAssertEqual(engine.skippedFiles, 0)

        try copyFiles([("small.bin", 10), ("huge.bin", 5_000)])
        XCTAssertEqual(engine.skippedFiles, 1)
        let peer = TestPeer(trustedBy: engine)
        engine.receive(peer.clip("from another Mac"))
        settle()
        XCTAssertEqual(engine.skippedFiles, 0)
    }
}
