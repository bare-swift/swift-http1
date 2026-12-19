// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

import HTTP
import Testing

@testable import HTTP1

private let chunkedResponse = response(200, [("transfer-encoding", "chunked")])

/// Port of `client/test/state_recv_body.rs`.
@Suite struct ClientRecvBodyTests {
    @Test func closeDelimited() throws {
        var call = ClientScenario.get("https://q.test").toRecvBody()
        var output: [UInt8] = []
        var can = call.canProceed
        #expect(can)
        let (used, produced) = try call.read(b("hello"), into: &output, maxBytes: 1024)
        #expect(used == 5)
        #expect(produced == 5)
        let reason = call.inner.closeReason.first
        #expect(reason == .closeDelimitedBody)
        #expect(str(output) == "hello")
        can = call.canProceed
        #expect(can)
    }

    @Test func chunkedPartial() throws {
        var call = ClientScenario.get("https://q.test").response(chunkedResponse).toRecvBody()
        let steps: [(String, Int, Int, Bool)] = [
            ("5\r", 0, 0, false),
            ("5\r\nhel", 6, 3, false),
            ("lo", 2, 2, false),
            ("\r\n", 2, 0, false),
            ("0\r\n\r\n", 5, 0, true),
        ]
        for (input, expUsed, expProduced, expCan) in steps {
            var output: [UInt8] = []
            let (used, produced) = try call.read(b(input), into: &output, maxBytes: 1024)
            #expect(used == expUsed, "\(input.debugDescription)")
            #expect(produced == expProduced, "\(input.debugDescription)")
            let can = call.canProceed
            #expect(can == expCan, "\(input.debugDescription)")
        }
    }

    @Test func chunkedFull() throws {
        var call = ClientScenario.get("https://q.test").response(chunkedResponse).toRecvBody()
        var output: [UInt8] = []
        let (used, produced) = try call.read(b("5\r\nhello\r\n0\r\n\r\n"), into: &output, maxBytes: 1024)
        #expect(used == 15)
        #expect(produced == 5)
        #expect(str(output) == "hello")
        let can = call.canProceed
        #expect(can)
    }

    @Test func chunkedStopBoundary() throws {
        var call = ClientScenario.get("https://q.test").response(chunkedResponse).toRecvBody()
        call.stopOnChunkBoundary(true)
        var boundary = call.isOnChunkBoundary
        #expect(boundary)

        var output: [UInt8] = []
        var (used, produced) = try call.read(b("5\r\nhello\r\n0\r\n\r\n"), into: &output, maxBytes: 1024)
        #expect(used == 10)
        #expect(produced == 5)
        #expect(str(output) == "hello")
        boundary = call.isOnChunkBoundary
        #expect(boundary)

        output = []
        (used, produced) = try call.read(b("0\r\n\r\n"), into: &output, maxBytes: 1024)
        #expect(used == 5)
        #expect(produced == 0)
        let can = call.canProceed
        #expect(can)
    }

    @Test func contentLength() throws {
        var call = ClientScenario.get("https://q.test").response(response(200, [("content-length", "5")])).toRecvBody()
        var output: [UInt8] = []
        var (used, produced) = try call.read(b("hel"), into: &output, maxBytes: 1024)
        #expect(used == 3)
        #expect(produced == 3)
        #expect(str(output) == "hel")
        var can = call.canProceed
        #expect(!can)

        output = []
        (used, produced) = try call.read(b("lo"), into: &output, maxBytes: 1024)
        #expect(used == 2)
        #expect(produced == 2)
        #expect(str(output) == "lo")
        can = call.canProceed
        #expect(can)
    }
}

/// Port of `client/test/state_redirect.rs`.
@Suite struct ClientRedirectTests {
    private func newCall(_ s: ClientScenario, _ auth: RedirectAuthHeaders = .never) throws -> Call<CallState.Prepare>? {
        var redirect = s.toRedirect()
        return try redirect.asNewCall(auth)
    }

    private func newURI(_ from: String, _ location: String) throws -> String {
        guard let call = try newCall(ClientScenario.get(from).redirect(302, location)) else {
            Issue.record("expected a new call")
            return ""
        }
        return call.uri.description
    }

    private struct Missing: Error {}

    private func required(_ call: consuming Call<CallState.Prepare>?) throws -> Call<CallState.Prepare> {
        guard let call else {
            Issue.record("expected a new call")
            throw Missing()
        }
        return call
    }

    private func written(_ call: consuming Call<CallState.Prepare>) throws -> String {
        var send = call.proceed()
        var out: [UInt8] = []
        _ = try send.write(into: &out, maxBytes: 1024)
        return str(out)
    }

    @Test func withoutRecvBody() {
        _ = ClientScenario.get("https://a.test").redirect(302, "https://b.test").toRedirect()
    }

    @Test func withRecvBody() {
        _ = ClientScenario.get("https://a.test").redirect(302, "https://b.test").recvBody("hi there", chunked: false)
            .toRedirect()
    }

    @Test func withRecvBody0() async {
        // A zero-length body goes straight to Redirect, so the scenario cannot reach RecvBody.
        await #expect(processExitsWith: .failure) {
            _ = ClientScenario.get("https://a.test").redirect(302, "https://b.test").recvBody("", chunked: false)
                .toRecvBody()
        }
    }

    @Test func absoluteURL() throws {
        #expect(try newURI("https://a.test", "https://b.test") == "https://b.test/")
    }

    @Test func relativeURLAbsolutePath() throws {
        #expect(try newURI("https://a.test", "/foo.html") == "https://a.test/foo.html")
    }

    @Test func relativeURLRelativePath() throws {
        #expect(try newURI("https://a.test/x/foo.html", "y/bar.html") == "https://a.test/x/y/bar.html")
    }

    @Test func relativeURLParentRelative() throws {
        #expect(try newURI("https://a.test/x/foo.html", "../bar.html") == "https://a.test/bar.html")
    }

    @Test func relativeURLDotRelative() throws {
        #expect(try newURI("https://a.test/x/foo.html", "./bar.html") == "https://a.test/x/bar.html")
    }

    @Test func relativeURLDotDotdotRelative() throws {
        #expect(try newURI("https://a.test/x/foo.html", "./../bar.html") == "https://a.test/bar.html")
    }

    @Test func relativeURLParentOverflowRelative() {
        var redirect = ClientScenario.get("https://a.test/x/foo.html").redirect(302, "../../bar.html").toRedirect()
        do {
            _ = try redirect.asNewCall(.never)
            Issue.record("expected an error")
        } catch {
            #expect(error == .badLocationHeader("../../bar.html"))
        }
    }

    @Test func lastLocationHeader() throws {
        let r = response(
            301,
            [
                ("location", "https://b.test"), ("location", "https://c.test"),
                ("location", "https://d.test"), ("location", "https://e.test"),
            ])
        let call = try newCall(ClientScenario.get("https://a.test").response(r))
        #expect(call?.uri.description == "https://e.test/")
    }

    @Test func changeRedirectMethods() throws {
        let moved: [(String, String?)] = [
            ("GET", "GET"), ("HEAD", "HEAD"), ("POST", "GET"), ("PUT", "GET"), ("PATCH", "GET"),
            ("DELETE", "GET"), ("OPTIONS", "GET"), ("CONNECT", "GET"), ("TRACE", "GET"),
        ]
        let kept: [(String, String?)] = [
            ("GET", "GET"), ("HEAD", "HEAD"), ("POST", nil), ("PUT", nil), ("PATCH", nil),
            ("DELETE", nil), ("OPTIONS", "OPTIONS"), ("CONNECT", "CONNECT"), ("TRACE", "TRACE"),
        ]
        let table: [(UInt16, [(String, String?)])] = [(302, moved), (301, moved), (307, kept), (308, kept)]
        for (status, methods) in table {
            for (from, to) in methods {
                let call = try newCall(ClientScenario.method(from, "https://a.test").redirect(status, "https://b.test"))
                let method = call?.method.rawValue
                #expect(method == to, "\(status) \(from) -> \(String(describing: to))")
            }
        }
    }

    @Test func keepAuthHeaderNever() throws {
        let s = ClientScenario.get("https://a.test/foo").header("authorization", "some secret")
            .redirect(302, "https://a.test/bar")
        let call = try required(newCall(s, .never))
        #expect(try written(call) == "GET /bar HTTP/1.1\r\nhost: a.test\r\n\r\n")
    }

    @Test func keepAuthHeaderSameHost() throws {
        let s = ClientScenario.get("https://a.test:123/foo").header("authorization", "some secret")
            .redirect(302, "https://a.test:234/bar")
        let call = try required(newCall(s, .sameHost))
        #expect(try written(call) == "GET /bar HTTP/1.1\r\nhost: a.test:234\r\nauthorization: some secret\r\n\r\n")
    }

    @Test func dontKeepAuthHeaderDifferentHost() throws {
        let s = ClientScenario.get("https://a.test/foo").header("authorization", "some secret")
            .redirect(302, "https://b.test/bar")
        let call = try required(newCall(s, .sameHost))
        #expect(try written(call) == "GET /bar HTTP/1.1\r\nhost: b.test\r\n\r\n")
    }

    @Test func dontKeepCookieHeader() throws {
        let s = ClientScenario.get("https://a.test/foo").header("x-my", "ya").header("cookie", "secret=value")
            .redirect(302, "https://b.test/bar")
        let call = try required(newCall(s, .sameHost))
        #expect(try written(call) == "GET /bar HTTP/1.1\r\nhost: b.test\r\nx-my: ya\r\n\r\n")
    }

    @Test func dontKeepContentLength() throws {
        let s = ClientScenario.post("https://a.test/foo").header("x-my", "ya").sendBody("123", chunked: false)
            .redirect(302, "https://b.test/bar")
        let call = try required(newCall(s, .sameHost))
        #expect(try written(call) == "GET /bar HTTP/1.1\r\nhost: b.test\r\nx-my: ya\r\n\r\n")
    }

    @Test func canSetCookieOnRedirectedRequest() throws {
        let s = ClientScenario.get("https://a.test").header("cookie", "not redirected").redirect(302, "https://b.test")
        var call = try required(newCall(s, .never))
        try call.header("cookie", "hello")
        #expect(try written(call) == "GET / HTTP/1.1\r\ncookie: hello\r\nhost: b.test\r\n\r\n")
    }
}

/// Port of `client/test/state_cleanup.rs`.
@Suite struct ClientCleanupTests {
    private func mustClose(_ s: ClientScenario) -> Bool { s.toCleanup().mustCloseConnection }

    private func reasons(_ s: ClientScenario) -> [CloseReason] { s.toCleanup().inner.closeReason }

    @Test func reuseWithoutSendBody() {
        #expect(!mustClose(ClientScenario.get("https://a.test").response(response()).recvBody("hello", chunked: false)))
    }

    @Test func reuseWithSendBody() {
        #expect(
            !mustClose(
                ClientScenario.post("https://a.test").sendBody("hi", chunked: false).response(response())
                    .recvBody("hello", chunked: false)))
    }

    @Test func reuseWithoutRecvBody() {
        #expect(!mustClose(ClientScenario.head("https://a.test").response(response())))
    }

    @Test func reuseAfterRedirect() {
        #expect(!mustClose(ClientScenario.get("https://a.test").redirect(302, "https://b.test")))
    }

    @Test func closeDueToHTTP10() {
        let s = ClientScenario.get("https://a.test").version(.http10)
        #expect(reasons(s).first == .closeDelimitedBody)
        #expect(mustClose(s))
    }

    @Test func http10ResponsePersistence() {
        let cases: [(String?, Bool)] = [
            (nil, true), ("Keep-Alive", false), ("other, KEEP-ALIVE", false), ("keep-alive, close", true),
        ]
        for (connection, expected) in cases {
            var headers = [("content-length", "2")]
            if let connection { headers.append(("connection", connection)) }
            let s = ClientScenario.get("https://a.test").response(response(200, version: .http10, headers))
                .recvBody("ok", chunked: false)
            #expect(mustClose(s) == expected, "\(String(describing: connection))")
        }
    }

    @Test func http10ResponseWithoutBodyMustClose() {
        #expect(mustClose(ClientScenario.head("https://a.test").response(response(200, version: .http10))))
    }

    @Test func amendedConnectionCloseMustClose() throws {
        var call = ClientScenario.get("https://a.test").toPrepare()
        try call.header("connection", "keep-alive, Close")
        let reasons = call.inner.closeReason
        #expect(reasons.contains(.clientConnectionClose))
    }

    @Test func successfulConnectIsNotReusable() {
        for status: UInt16 in [200, 204] {
            let s = ClientScenario.connect("https://a.test").response(response(status))
            #expect(mustClose(s))
            #expect(reasons(s).contains(.connectTunnel))
        }
    }

    @Test func unframedRedirectIsCloseDelimited() throws {
        var body = ClientScenario.get("https://a.test").response(response(302, [("location", "/next")])).toRecvBody()
        let mode = body.bodyMode
        #expect(mode == .closeDelimited)
        var output: [UInt8] = []
        let (consumed, written) = try body.read(b("redirect body"), into: &output, maxBytes: 16)
        #expect(consumed == 13)
        #expect(written == 13)
        #expect(str(output) == "redirect body")
        guard case .redirect(let call)? = body.proceed() else {
            Issue.record("expected redirect")
            return
        }
        let close = call.mustCloseConnection
        #expect(close)
    }

    @Test func closeDueToClientConnectionClose() {
        let s = ClientScenario.get("https://a.test").header("connection", "close")
        #expect(reasons(s).first == .clientConnectionClose)
        #expect(mustClose(s))
    }

    @Test func closeDueToServerConnectionClose() {
        let s = ClientScenario.get("https://a.test").response(response(200, [("connection", "close")]))
        #expect(reasons(s).first == .serverConnectionClose)
        #expect(mustClose(s))
    }

    @Test func closeDueToNot100Continue() throws {
        var call = ClientScenario.post("https://q.test").header("expect", "100-continue").sendBody("hi", chunked: false)
            .toAwait100()
        let input = ClientScenario.get("https://q.test").response(response(403)).writeResponse()
        _ = try call.tryRead100(input[...])
        let first = call.inner.closeReason.first
        #expect(first == .not100Continue)
    }

    @Test func closeDueToCloseDelimitedBody() {
        let s = ClientScenario.get("https://a.test")
        #expect(reasons(s).first == .closeDelimitedBody)
        #expect(mustClose(s))
    }

    @Test func closeDueToServerConnectionCloseCapitalized() {
        let s = ClientScenario.get("https://a.test").response(response(200, [("connection", "Close")]))
        #expect(reasons(s).contains(.serverConnectionClose))
        #expect(mustClose(s))
    }

    @Test func closeDueToServerConnectionCloseInList() {
        let s = ClientScenario.get("https://a.test").response(response(200, [("connection", "keep-alive, close")]))
        #expect(reasons(s).contains(.serverConnectionClose))
        #expect(mustClose(s))
    }

    @Test func closeDueToClientConnectionCloseCapitalized() {
        let s = ClientScenario.get("https://a.test").header("connection", "Close")
        #expect(reasons(s).contains(.clientConnectionClose))
        #expect(mustClose(s))
    }
}
