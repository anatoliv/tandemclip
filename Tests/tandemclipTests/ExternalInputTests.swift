import XCTest
import Sentry
@testable import tandemclip

/// Things that come from outside and reach the user, or leave the Mac:
/// links in clips, the supporters list, crash reports.
@MainActor
final class ExternalInputTests: XCTestCase {

    // MARK: Quick actions

    private func links(_ text: String) -> [URL] {
        QuickAction.detect(in: text).compactMap { if case let .openLink(url) = $0.kind { return url }; return nil }
    }

    func testOnlyWebLinksCanBeOpened() {
        XCTAssertEqual(links("see https://example.com/a and http://example.org").count, 2)
        for text in ["file:///Applications/Calculator.app", "ssh://host.example.com", "smb://nas.example.com/share",
                     "x-apple.systempreferences:com.apple.preference.security", "ftp://example.com/f",
                     "vnc://host.example.com", "javascript:alert(1)"] {
            XCTAssertEqual(links("open \(text) now"), [], text)
        }
    }

    func testSavingNeverOverwrites() throws {
        let dir = TestFiles.directory("Downloads")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let previous = QuickAction.downloadsDirectory
        QuickAction.downloadsDirectory = { dir }
        defer { QuickAction.downloadsDirectory = previous }
        let mine = dir.appendingPathComponent("report.pdf")
        try Data("mine".utf8).write(to: mine)
        let snap = ClipSnapshot(parts: [:], files: [ClipFile(name: "report.pdf", data: Data("theirs".utf8))])
        let item = HistoryItem(snapshot: snap, hash: snap.hash, timestamp: 0, label: "report.pdf", source: "Peer")
        let save = QuickAction(kind: .saveToDownloads, title: "", symbol: "")
        XCTAssertEqual(save.perform(on: item), "Saved 1 file to Downloads")
        XCTAssertEqual(save.perform(on: item), "Saved 1 file to Downloads")
        XCTAssertEqual(try String(contentsOf: mine, encoding: .utf8), "mine")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted(),
                       ["report 1.pdf", "report 2.pdf", "report.pdf"])
    }

    // MARK: Supporters list

    private func load(_ body: String, status: Int = 200, cache: URL) async -> [TandemSupporter] {
        let store = TandemSupportersStore(cacheURL: cache) { request in
            (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
        await store.loadIfNeeded()
        return store.supporters
    }

    func testABadSupportersResponseKeepsTheCachedList() async throws {
        let cache = TestFiles.directory("supporters.json")
        let good = #"{"version":1,"supporters":[{"name":"Ada","url":"https://example.com"}]}"#
        let first = await load(good, cache: cache)
        XCTAssertEqual(first.map(\.name), ["Ada"])
        for (body, status) in [(#"{"supporters":[{"name":"Error page"}]}"#, 500), ("<html>", 200), (#"{"supporters":3}"#, 200)] {
            let now = await load(body, status: status, cache: cache)
            XCTAssertEqual(now.map(\.name), ["Ada"], body)
        }
        XCTAssertEqual(try String(contentsOf: cache, encoding: .utf8), good)
    }

    func testSupporterLinksAreHTTPSOnly() async {
        let list = await load(#"{"supporters":[{"name":"a","url":"https://example.com"},{"name":"b","url":"http://example.com"},{"name":"c","url":"file:///etc/passwd"},{"name":"d"}]}"#,
                              cache: TestFiles.directory("supporters.json"))
        XCTAssertEqual(list.map(\.name), ["a", "b", "c", "d"])
        XCTAssertEqual(list.map { $0.url != nil }, [true, false, false, false])
    }

    // MARK: Crash reports

    func testReportsCarryNoHomePathUserOrRequest() throws {
        let options = Options()
        CrashReporting.configure(options, dsn: "https://public-key@ingest.crashbox.dev/6bb1b202-8b83-4ec4-9151-f4ef7548e544",
                                 environment: "production")
        let secret = NSHomeDirectory() + "/Documents/plan.txt"
        let event = Event()
        event.message = SentryMessage(formatted: "could not read \(secret)")
        event.exceptions = [Exception(value: "no such file \(secret)", type: "NSError")]
        let crumb = Breadcrumb(level: .info, category: "file")
        crumb.message = "opened \(secret)"
        event.breadcrumbs = [crumb]
        event.user = User(userId: "someone")
        event.serverName = "Someone's Mac"
        event.request = SentryRequest()

        let sent = try XCTUnwrap(options.beforeSend?(event))
        XCTAssertNil(sent.user)
        XCTAssertNil(sent.serverName)
        XCTAssertNil(sent.request)
        XCTAssertEqual(sent.message?.formatted, "could not read ~/Documents/plan.txt")
        XCTAssertEqual(sent.exceptions?.first?.value, "no such file ~/Documents/plan.txt")
        XCTAssertEqual(sent.breadcrumbs?.first?.message, "opened ~/Documents/plan.txt")
        let wire = String(decoding: try JSONSerialization.data(withJSONObject: sent.serialize()), as: UTF8.self)
            .replacingOccurrences(of: "\\/", with: "/")
        XCTAssertFalse(wire.contains(NSHomeDirectory()))
    }
}
