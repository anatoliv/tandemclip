import XCTest
import AppKit
@testable import tandemclip

/// Copied pictures. macOS offers an uncompressed TIFF version of any picture
/// copied as PNG or JPEG, so a 50 KB screenshot used to count as 6 MB and was
/// dropped without a word.
@MainActor
final class PictureCaptureTests: XCTestCase {
    private var engine: SyncEngine!

    override func setUp() async throws {
        try await super.setUp()
        engine = .isolated()
        engine.watcher.start()
    }

    /// A screen-like picture: small as PNG, `width * height * 4` bytes as TIFF.
    private func picture(_ width: Int, _ height: Int) -> NSBitmapImageRep {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.systemTeal.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        NSColor.white.setFill()
        for i in 0..<20 { NSRect(x: 40, y: i * 40, width: 300 + i * 17, height: 12).fill() }
        NSGraphicsContext.restoreGraphicsState()
        return rep
    }

    private func png(_ width: Int, _ height: Int) -> Data {
        picture(width, height).representation(using: .png, properties: [:])!
    }

    private func copy(_ items: [NSPasteboard.PasteboardType: Data]) {
        engine.pasteboard.clearContents()
        for (type, data) in items { engine.pasteboard.setData(data, forType: type) }
        settle()
    }

    private func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.8)) }

    private var captured: [ClipKind: Data]? { engine.history.first?.snapshot.parts }

    func testFullScreenScreenshotIsCaptured() {
        let shot = png(3024, 1964)
        XCTAssertLessThan(shot.count, 1_000_000)
        copy([.png: shot])
        XCTAssertEqual(captured, [.png: shot], "the PNG alone, without macOS's uncompressed copy")
        XCTAssertNil(engine.copyTooLarge)
    }

    func testTIFFIsLeftOutEvenWhenItWouldFit() {
        let small = picture(200, 100)
        let shot = small.representation(using: .png, properties: [:])!
        copy([.png: shot, .tiff: small.tiffRepresentation!])
        XCTAssertEqual(captured, [.png: shot])
    }

    func testPictureCopiedOnlyAsTIFFIsCapturedWhenItsPNGFits() throws {
        copy([.tiff: picture(1600, 1000).tiffRepresentation!])
        XCTAssertEqual(captured.map { Set($0.keys) }, [.png])
        let rep = try XCTUnwrap(captured?[.png].flatMap { NSBitmapImageRep(data: $0) })
        XCTAssertEqual([rep.pixelsWide, rep.pixelsHigh], [1600, 1000])
    }

    func testPictureCopiedOnlyAsJPEGIsCaptured() {
        let jpeg = picture(2400, 1600).representation(using: .jpeg, properties: [:])!
        copy([.init("public.jpeg"): jpeg])
        XCTAssertEqual(captured.map { Set($0.keys) }, [.png])
    }

    func testTIFFThatFitsIsKeptAsItIs() {
        let tiff = picture(200, 100).tiffRepresentation!
        copy([.tiff: tiff])
        XCTAssertEqual(captured, [.tiff: tiff])
    }

    func testRichTextSurvivesAPictureOfItself() {
        // Word and Excel add a picture of the copied text.
        let rtf = Data("{\\rtf1 hello}".utf8)
        copy([.string: Data("hello".utf8), .rtf: rtf, .png: png(1600, 1000)])
        XCTAssertEqual(captured?[.rtf], rtf)
        XCTAssertEqual(captured?[.text], Data("hello".utf8))
    }

    func testPictureOverTheLimitSaysSo() {
        engine.config.maxClipBytes = 1_000
        engine.applyConfig()
        copy([.png: png(800, 600)])
        XCTAssertTrue(engine.history.isEmpty)
        XCTAssertEqual(engine.copyTooLarge, .nothing)
        XCTAssertEqual(MenuBarController.copyTooLargeTitle(.nothing, limit: 5_000_000),
                       "⚠︎ Last copy skipped: over the 5 MB limit")

        engine.pasteboard.clearContents()
        engine.pasteboard.setString("next copy", forType: .string)
        settle()
        XCTAssertNil(engine.copyTooLarge, "the notice goes when the clipboard moves on")

        copy([.png: png(800, 600)])
        XCTAssertEqual(engine.copyTooLarge, .nothing)
        engine.receive(TestPeer(trustedBy: engine).clip("from another Mac"))
        XCTAssertNil(engine.copyTooLarge)
    }

    func testPictureOverTheLimitWithTextSaysOnlyTheTextWasKept() {
        engine.config.maxClipBytes = 1_000
        engine.applyConfig()
        copy([.string: Data("caption".utf8), .png: png(800, 600)])
        XCTAssertEqual(captured, [.text: Data("caption".utf8)])
        XCTAssertEqual(engine.copyTooLarge, .textOnly)
        XCTAssertEqual(MenuBarController.copyTooLargeTitle(.textOnly, limit: 5_000_000),
                       "⚠︎ Last copy kept as text only: over the 5 MB limit")
    }

    func testPictureWithPicturesTurnedOffSaysNothing() {
        engine.config.syncImages = false
        copy([.png: png(3024, 1964)])
        XCTAssertTrue(engine.history.isEmpty)
        XCTAssertNil(engine.copyTooLarge)
    }

    func testTextOverTheLimitSaysSo() {
        engine.config.maxClipBytes = 1_000
        engine.applyConfig()
        copy([.string: Data(repeating: 0x61, count: 2_000)])
        XCTAssertTrue(engine.history.isEmpty)
        XCTAssertEqual(engine.copyTooLarge, .nothing)
    }
}
