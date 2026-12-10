import XCTest
import Network
@testable import tandemclip

/// The ChatGPT sign-in redirect listener on port 1455.
final class CodexCallbackServerTests: XCTestCase {
    private func get(_ path: String) -> String { "GET \(path) HTTP/1.1\r\nHost: localhost:1455\r\n\r\n" }

    func testListenerIsLoopbackOnly() {
        XCTAssertEqual(CodexCallbackServer.listenerParameters().requiredInterfaceType, .loopback,
                       "the redirect is to localhost; LAN hosts must not reach the port")
    }

    /// Review round 2: a second gate behind requiredInterfaceType refuses any
    /// connection whose remote address is not this Mac.
    func testOnlyLoopbackRemoteAddressesAreServed() {
        func ep(_ host: String) -> NWEndpoint { .hostPort(host: NWEndpoint.Host(host), port: 50_000) }
        XCTAssertTrue(CodexCallbackServer.isLoopback(ep("127.0.0.1")))
        XCTAssertTrue(CodexCallbackServer.isLoopback(ep("::1")))
        XCTAssertTrue(CodexCallbackServer.isLoopback(ep("::ffff:127.0.0.1")))
        XCTAssertFalse(CodexCallbackServer.isLoopback(ep("192.0.2.10")))
        XCTAssertFalse(CodexCallbackServer.isLoopback(ep("fe80::1")))
        XCTAssertFalse(CodexCallbackServer.isLoopback(ep("localhost")), "a name is not an address")
    }

    func testCallbackReturnsCodeAndState() {
        let r = CodexCallbackServer.evaluate(get("/auth/callback?code=abc&state=s1"), expectedState: "s1")
        XCTAssertEqual(r.status, "200 OK")
        guard case let .success(value)? = r.outcome else { return XCTFail("expected success") }
        XCTAssertEqual(value, .init(code: "abc", state: "s1"))
    }

    func testMismatchedStateIsIgnoredAndKeepsListening() {
        let r = CodexCallbackServer.evaluate(get("/auth/callback?error=access_denied&state=other"),
                                             expectedState: "s1")
        XCTAssertNil(r.outcome, "another page must not be able to abort the sign-in")
        XCTAssertTrue(r.status.hasPrefix("400"))
    }

    func testOtherPathsAreIgnored() {
        let r = CodexCallbackServer.evaluate(get("/?error=x"), expectedState: "s1")
        XCTAssertNil(r.outcome)
        XCTAssertTrue(r.status.hasPrefix("404"))
    }

    func testErrorPageEscapesQueryValues() {
        let r = CodexCallbackServer.evaluate(
            get("/auth/callback?state=s1&error=%3Cscript%3Ex%3C/script%3E&error_description=%3Cb%3Ehi"),
            expectedState: "s1")
        XCTAssertFalse(r.body.contains("<script>"))
        XCTAssertFalse(r.body.contains("<b>hi"))
        XCTAssertTrue(r.body.contains("&lt;script&gt;"))
        guard case .failure(.authorizeError)? = r.outcome else { return XCTFail("expected provider error") }
    }

    func testAbandonedSignInTimesOut() async {
        let server = CodexCallbackServer(expectedState: "s1", timeout: 0.2)
        do {
            _ = try await server.awaitCallback()
            XCTFail("expected a timeout")
        } catch CodexCallbackServer.CallbackError.timedOut {
            // expected
        } catch CodexCallbackServer.CallbackError.portBusy {
            // Port 1455 is held by something else on this Mac; the timeout
            // path can't be exercised here.
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }

    /// Live: real HTTP request to the listener (old and new API alike).
    func testLiveErrorPageIsEscaped() async throws {
        let server = CodexCallbackServer()
        let listen = Task { try await server.awaitCallback() }
        try await Task.sleep(nanoseconds: 300_000_000)
        let url = URL(string: "http://127.0.0.1:1455/auth/callback?error=%3Cscript%3Ealert(1)%3C/script%3E")!
        let body: String
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            body = String(decoding: data, as: UTF8.self)
        } catch {
            server.cancel()
            _ = try? await listen.value
            throw XCTSkip("port 1455 not reachable here: \(error)")
        }
        _ = try? await listen.value
        XCTAssertFalse(body.contains("<script>"), "query text must not become markup")
    }
}
