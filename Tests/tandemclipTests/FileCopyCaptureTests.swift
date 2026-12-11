import XCTest
import AppKit
@testable import tandemclip

/// A file copy must always be captured by the watcher (history / shareable
/// snapshot), independent of the auto-sync preference — that toggle gates
/// broadcasting in SyncEngine, not capture. Regression for the silent no-op
/// where a Finder file copy produced nothing at all.
@MainActor
final class FileCopyCaptureTests: XCTestCase {

    private func makeTempFile(_ name: String, _ contents: String) -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tandemclip-tests", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        try! Data(contents.utf8).write(to: url)
        return url
    }

    /// Emulate a Finder file copy: file URL + filename string on the pasteboard.
    private func finderCopy(_ urls: [URL], to pb: NSPasteboard) {
        pb.clearContents()
        pb.writeObjects(urls as [NSURL])
        pb.setString(urls.map { $0.lastPathComponent }.joined(separator: "\n"), forType: .string)
    }

    func testFileCopyIsAlwaysCaptured() {
        let file = makeTempFile("capture.txt", "captured bytes")
        let watcher = ClipboardWatcher.isolated()
        var captured: ClipSnapshot?
        watcher.onLocalCopy = { snap, _ in captured = snap }
        watcher.start()
        finderCopy([file], to: watcher.pasteboard)
        RunLoop.main.run(until: Date().addingTimeInterval(1.0))

        XCTAssertEqual(captured?.files.count, 1, "file copy was not captured")
        XCTAssertEqual(captured?.files.first?.name, "capture.txt")
        XCTAssertEqual(captured.flatMap { String(data: $0.files.first?.data ?? Data(), encoding: .utf8) },
                       "captured bytes")
        XCTAssertNil(captured?.parts[.text], "filename must not be captured as text")
    }
}
