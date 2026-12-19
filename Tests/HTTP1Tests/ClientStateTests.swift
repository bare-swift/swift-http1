// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

import HTTP
import Testing

@testable import HTTP1

private func headersVec(_ call: borrowing Call<CallState.Prepare>) -> [String] {
    call.inner.request.headers.map { "\($0.name.rawValue): \($0.value.description)" }
}

/// Port of `client/test/state_prepare.rs`.
@Suite struct ClientPrepareTests {
    @Test func proceedWithoutAmendedHeaders() {
        let call = ClientScenario.get("https://q.test").toPrepare()
        #expect(headersVec(call) == [])
        _ = call.proceed()
    }

    @Test func proceedWithAmendedHeaders() throws {
        var call = ClientScenario.get("https://q.test").toPrepare()
        try call.header("Cookie", "name=bar")
        try call.header("Cookie", "name2=baz")
        #expect(headersVec(call) == ["cookie: name=bar", "cookie: name2=baz"])
        _ = call.proceed()
    }
}

/// Port of `client/test/state_send_request.rs`.
@Suite struct ClientSendRequestTests {
    @Test func writeRequest() throws {
        var call = ClientScenario.get("https://q.test").toSendRequest()
        var can = call.canProceed
        #expect(!can)
        var out: [UInt8] = []
        let n = try call.write(into: &out, maxBytes: 1024)
        #expect(n == 32)
        #expect(str(out) == "GET / HTTP/1.1\r\nhost: q.test\r\n\r\n")
        can = call.canProceed
        #expect(can)
    }

    @Test func shortBuffer() {
        var call = ClientScenario.get("https://q.test").toSendRequest()
        var out: [UInt8] = []
        #expect(error { () throws(HTTP1Error) in try call.write(into: &out, maxBytes: 10) } == .outputOverflow)
        let can = call.canProceed
        #expect(!can)
    }

    private func proceed(_ s: ClientScenario) throws -> SendRequestResult? {
        var call = s.toSendRequest()
        var out: [UInt8] = []
        _ = try call.write(into: &out, maxBytes: 1024)
        return try call.proceed()
    }

    @Test func proceedWithoutBody() throws {
        guard case .recvResponse? = try proceed(.get("https://q.test")) else {
            Issue.record("Method without body should result in RecvResponse")
            return
        }
    }

    @Test func proceedWithBody() throws {
        guard case .sendBody? = try proceed(.post("https://q.test")) else {
            Issue.record("Method with body should result in SendBody")
            return
        }
    }

    @Test func proceedWithAwait100() throws {
        guard case .await100? = try proceed(ClientScenario.post("https://q.test").header("expect", "100-continue")) else {
            Issue.record("Method with body and Expect: 100-continue should result in Await100")
            return
        }
    }

    @Test func proceedWithoutBodyAndExpect100() throws {
        guard case .recvResponse? = try proceed(ClientScenario.get("https://q.test").header("expect", "100-continue")) else {
            Issue.record("Method without body and Expect: 100-continue should result in RecvResponse")
            return
        }
    }

    @Test func conflictingBodyHeadersAreRejected() {
        var call = Call(request: request("POST", "http://example.test/", [("content-length", "5"), ("transfer-encoding", "chunked")])).proceed()
        var out: [UInt8] = []
        #expect(error { () throws(HTTP1Error) in try call.write(into: &out, maxBytes: 1024) } == .conflictingBodyHeaders)
    }

    private func writeAbsoluteForm(_ req: RequestHead) throws -> String {
        var prepare = Call(request: req)
        prepare.absoluteForm(true)
        var call = prepare.proceed()
        return try writeHead(&call)
    }

    @Test func absoluteFormRequestLine() throws {
        for (uri, line) in [
            ("http://q.test:8080/path?x=1", "GET http://q.test:8080/path?x=1 HTTP/1.1\r\n"),
            ("http://q.test", "GET http://q.test/ HTTP/1.1\r\n"),
            ("http://q.test?x=1", "GET http://q.test/?x=1 HTTP/1.1\r\n"),
            ("http://q.test:80/a", "GET http://q.test/a HTTP/1.1\r\n"),
            ("https://q.test:443/a", "GET https://q.test/a HTTP/1.1\r\n"),
            ("http://[::1]:8080/a", "GET http://[::1]:8080/a HTTP/1.1\r\n"),
            ("http://[::1]/a", "GET http://[::1]/a HTTP/1.1\r\n"),
        ] {
            let written = try writeAbsoluteForm(request("GET", uri))
            #expect(written.hasPrefix(line), "\(uri): \(written)")
        }
    }

    @Test func absoluteFormKeepsHostHeader() throws {
        #expect(try writeAbsoluteForm(request("GET", "http://q.test:8080/a")) == "GET http://q.test:8080/a HTTP/1.1\r\nhost: q.test:8080\r\n\r\n")
    }

    @Test func absoluteFormLeavesOutUserinfo() throws {
        let written = try writeAbsoluteForm(request("GET", "http://user:pass@q.test/a"))
        #expect(written.hasPrefix("GET http://q.test/a HTTP/1.1\r\n"))
        #expect(!written.contains("user:pass"))
        #expect(written.contains("authorization: Basic dXNlcjpwYXNz\r\n"))
    }

    @Test func absoluteFormDoesNotApplyToConnect() throws {
        #expect(try writeAbsoluteForm(request("CONNECT", "q.test:443")).hasPrefix("CONNECT q.test:443 HTTP/1.1\r\n"))
    }
}

/// Port of `client/test/state_send_body.rs`.
@Suite struct ClientSendBodyTests {
    @Test func writeWithContentLength() throws {
        let input = b("hello")
        var call = ClientScenario.post("https://q.test").header("content-length", "5").toSendBody()
        let overhead = call.calculateMaxInput(3)
        #expect(overhead == 3)  // not chunked: the entire output can be used as input.
        var can = call.canProceed
        #expect(!can)
        var out: [UInt8] = []
        let (i1, o1) = try call.write(input, into: &out, maxBytes: 3)
        #expect(i1 == 3 && o1 == 3)
        #expect(str(out) == "hel")
        can = call.canProceed
        #expect(!can)
        var out2: [UInt8] = []
        let (i2, o2) = try call.write(input.dropFirst(i1), into: &out2, maxBytes: 3)
        #expect(i2 == 2 && o2 == 2)
        #expect(str(out2) == "lo")
        can = call.canProceed
        #expect(can)
    }

    @Test func writeWithContentLengthEmptySlices() throws {
        var call = ClientScenario.post("https://q.test").header("content-length", "5").toSendBody()
        var out: [UInt8] = []
        #expect(try call.write([], into: &out, maxBytes: 1024) == (0, 0))
        var can = call.canProceed
        #expect(!can)
        #expect(try call.write(b("hello"), into: &out, maxBytes: 1024) == (5, 5))
        can = call.canProceed
        #expect(can)
        for _ in 0..<3 {
            #expect(try call.write([], into: &out, maxBytes: 1024) == (0, 0))
        }
        can = call.canProceed
        #expect(can)
    }

    @Test func writeWithChunked() throws {
        var call = ClientScenario.post("https://q.test").toSendBody()
        let size = 21 * 1024 + 74
        let overhead = call.calculateMaxInput(size)
        #expect(overhead == 21554)
        var can = call.canProceed
        #expect(!can)
        var out: [UInt8] = []
        #expect(try call.write(b("hel"), into: &out, maxBytes: size) == (3, 8))
        #expect(str(out) == "3\r\nhel\r\n")
        out = []
        #expect(try call.write(b("lo"), into: &out, maxBytes: size) == (2, 7))
        #expect(str(out) == "2\r\nlo\r\n")
        can = call.canProceed
        #expect(!can)
        var short: [UInt8] = []
        #expect(try call.write([], into: &short, maxBytes: 4) == (0, 0))
        can = call.canProceed
        #expect(!can)
        out = []
        #expect(try call.write([], into: &out, maxBytes: size) == (0, 5))
        #expect(str(out) == "0\r\n\r\n")
        can = call.canProceed
        #expect(can)
    }

    @Test func sendBodyDespiteMethod() throws {
        var prepare = ClientScenario.delete("https://q.test").sendBody("DELETE should not have a body", chunked: true).toPrepare()
        prepare.forceSendBody()
        var call = prepare.proceed()
        var out: [UInt8] = []
        _ = try call.write(into: &out, maxBytes: 1024)
        guard case .sendBody? = try call.proceed() else {
            Issue.record("expected SendBody")
            return
        }
    }
}

/// Port of `client/test/state_await_100.rs`.
@Suite struct ClientAwait100Tests {
    let scenario = ClientScenario.put("https://q.test").header("expect", "100-continue")

    private func state(_ call: borrowing Call<CallState.Await100>) -> (keep: Bool, hasBody: Bool, reasons: [CloseReason]) {
        (call.canKeepAwait100, call.inner.state.writer.hasBody, call.inner.closeReason)
    }

    @Test func proceedWithout100Continue() {
        let call = scenario.toAwait100()
        let s = state(call)
        #expect(s.keep)
        #expect(s.hasBody)
        #expect(s.reasons.isEmpty)
        guard case .sendBody = call.proceed() else {
            Issue.record("proceed without 100-continue should go to SendBody")
            return
        }
    }

    @Test func proceedAfter100Continue() throws {
        var call = scenario.toAwait100()
        #expect(try call.tryRead100(b("HTTP/1.1 100 Continue\r\n\r\n")) == 25)
        let s = state(call)
        #expect(!s.keep)
        #expect(s.hasBody)
        #expect(s.reasons.isEmpty)
        guard case .sendBody = call.proceed() else {
            Issue.record("proceed after 100-continue should go to SendBody")
            return
        }
    }

    private func refused(_ input: String) throws {
        var call = scenario.toAwait100()
        #expect(try call.tryRead100(b(input)) == 0)
        let s = state(call)
        #expect(!s.keep)
        #expect(!s.hasBody)
        #expect(!s.reasons.isEmpty)
        guard case .recvResponse = call.proceed() else {
            Issue.record("proceed after \(input) should go to RecvResponse")
            return
        }
    }

    @Test func proceedAfter403() throws { try refused("HTTP/1.1 403 Forbidden\r\n\r\n") }
    @Test func proceedAfter200() throws { try refused("HTTP/1.1 200 Ok\r\n\r\n") }
    @Test func proceedAfter403WithHeaders() throws { try refused("HTTP/1.1 403 Forbidden\r\nContent-Length: 100\r\n") }

    @Test func proceedAfter100ContinueWithHeaders() throws {
        var call = scenario.toAwait100()
        let input = "HTTP/1.1 100 Continue\r\nAlt-Svc: h3=\":443\"; ma=2592000\r\n\r\n"
        #expect(try call.tryRead100(b(input)) == input.utf8.count)
        let s = state(call)
        #expect(!s.keep)
        #expect(s.hasBody)
        #expect(s.reasons.isEmpty)
        guard case .sendBody = call.proceed() else {
            Issue.record("100 Continue with headers should still proceed to SendBody")
            return
        }
    }

    @Test func consumeInterimAndContinueWaiting() throws {
        for input in ["HTTP/1.1 102 Processing\r\n\r\n", "HTTP/1.1 103 Early Hints\r\n\r\n"] {
            var call = scenario.toAwait100()
            #expect(try call.tryRead100(b(input)) == input.utf8.count, "should be consumed")
            let s = state(call)
            #expect(s.keep, "Should continue waiting")
            #expect(s.hasBody, "Should still plan to send body")
            #expect(s.reasons.isEmpty, "No close reason yet")
        }
    }

    @Test func consumeMultiple1xxThen100Continue() throws {
        var call = scenario.toAwait100()
        for input in ["HTTP/1.1 102 Processing\r\n\r\n", "HTTP/1.1 103 Early Hints\r\n\r\n"] {
            #expect(try call.tryRead100(b(input)) == input.utf8.count)
            let keep = call.canKeepAwait100
            #expect(keep, "Should keep waiting")
        }
        #expect(try call.tryRead100(b("HTTP/1.1 100 Continue\r\n\r\n")) == 25)
        let s = state(call)
        #expect(!s.keep, "Should stop waiting after 100")
        #expect(s.hasBody)
        #expect(s.reasons.isEmpty)
        guard case .sendBody = call.proceed() else {
            Issue.record("proceed after 100-continue should go to SendBody")
            return
        }
    }

    @Test func switchingProtocols101StopsBodySend() throws {
        var call = scenario.toAwait100()
        #expect(try call.tryRead100(b("HTTP/1.1 101 Switching Protocols\r\n\r\n")) == 0, "101 is left for RecvResponse")
        let s = state(call)
        #expect(!s.keep)
        #expect(!s.hasBody)
        #expect(s.reasons.contains(.protocolSwitch))
        guard case .recvResponse = call.proceed() else {
            Issue.record("proceed after 101 should go to RecvResponse")
            return
        }
    }
}

/// Port of `client/test/state_recv_response.rs`.
@Suite struct ClientRecvResponseTests {
    static let response = "HTTP/1.1 200 OK\r\nContent-Length: 123\r\nContent-Type: text/plain\r\n\r\n"

    @Test func receiveIncompleteResponse() throws {
        let bytes = Array(Self.response.utf8)
        for i in 14..<(bytes.count - 1) {
            var call = ClientScenario.get("https://q.test").toRecvResponse()
            let (used, res) = try call.tryResponse(bytes[..<i], allowPartialRedirect: true)
            #expect(used == 0)
            #expect(res == nil)
            let can = call.canProceed
            #expect(!can)
        }
    }

    @Test func receiveCompleteResponse() throws {
        var call = ClientScenario.get("https://q.test").toRecvResponse()
        let (used, res) = try call.tryResponse(b(Self.response), allowPartialRedirect: true)
        #expect(used == 66)
        let r = try #require(res)
        #expect(r.version == .http11)
        #expect(r.status == .ok)
        #expect(r.headers.values(for: .contentLength).first == "123")
        #expect(r.headers.has(.contentType, "text/plain"))
        let can = call.canProceed
        #expect(can)
    }

    @Test func partialRedirectWithEmptyHeaderValue() throws {
        let input = "HTTP/1.1 302 Found\r\nX-Empty:\r\nLocation: https://q.test/other\r\n"
        var call = ClientScenario.get("https://q.test").toRecvResponse()
        let (used, res) = try call.tryResponse(b(input), allowPartialRedirect: true)
        #expect(used == input.utf8.count)
        let r = try #require(res, "partial redirect detected")
        #expect(r.status == .found)
        #expect(r.headers.values(for: .location).first == "https://q.test/other")
        #expect(r.headers.has(.connection, "close"))
        let can = call.canProceed
        #expect(can)
    }

    @Test func acceptedPartialRedirectDoesNotWaitForEOF() throws {
        var call = ClientScenario.get("https://q.test").toRecvResponse()
        let input = "HTTP/1.1 302 Found\r\nLocation: /other\r\n"
        let (used, res) = try call.tryResponse(b(input), allowPartialRedirect: true)
        #expect(used == input.utf8.count)
        #expect(res != nil)
        guard case .redirect(let redirect)? = call.proceed() else {
            Issue.record("accepted partial redirect must not wait for a response body or EOF")
            return
        }
        let mustClose = redirect.mustCloseConnection
        #expect(mustClose)
    }

    @Test func prepended100Continue() throws {
        var call = ClientScenario.post("https://q.test").header("expect", "100-continue").toRecvResponse()
        var r = try call.tryResponse(b("HTTP/1.1 100 Continue\r\n"), allowPartialRedirect: true)
        #expect(r.consumed == 0 && r.response == nil)
        var can = call.canProceed
        #expect(!can)
        r = try call.tryResponse(b("HTTP/1.1 100 Continue\r\n\r\n"), allowPartialRedirect: true)
        #expect(r.consumed == 25 && r.response == nil)
        can = call.canProceed
        #expect(!can)
        r = try call.tryResponse(b(Self.response), allowPartialRedirect: true)
        #expect(r.consumed == 66 && r.response != nil)
        can = call.canProceed
        #expect(can)
    }

    @Test func expect100Without100Continue() throws {
        var call = ClientScenario.post("https://q.test").header("expect", "100-continue").toRecvResponse()
        let r = try call.tryResponse(b(Self.response), allowPartialRedirect: true)
        #expect(r.consumed == 66 && r.response != nil)
        let can = call.canProceed
        #expect(can)
    }

    private func interimThenFinal(_ interims: [String], _ s: ClientScenario = .get("https://q.test")) throws {
        var call = s.toRecvResponse()
        for interim in interims {
            let r = try call.tryResponse(b(interim), allowPartialRedirect: true)
            #expect(r.consumed == interim.utf8.count)
            #expect(r.response == nil, "\(interim) should be consumed, not returned")
        }
        let r = try call.tryResponse(b(Self.response), allowPartialRedirect: true)
        #expect(r.consumed == 66)
        #expect(r.response?.status == .ok)
        let can = call.canProceed
        #expect(can)
    }

    @Test func unsolicited100ContinueOnGet() throws { try interimThenFinal(["HTTP/1.1 100 Continue\r\n\r\n"]) }
    @Test func unsolicited102Processing() throws { try interimThenFinal(["HTTP/1.1 102 Processing\r\n\r\n"]) }
    @Test func unsolicited103EarlyHints() throws {
        try interimThenFinal(["HTTP/1.1 103 Early Hints\r\nLink: </style.css>; rel=preload\r\n\r\n"])
    }

    @Test func multiple1xxResponsesInSequence() throws {
        try interimThenFinal(
            [
                "HTTP/1.1 103 Early Hints\r\nLink: </style.css>; rel=preload\r\n\r\n",
                "HTTP/1.1 100 Continue\r\n\r\n",
                "HTTP/1.1 102 Processing\r\n\r\n",
            ], ClientScenario.post("https://q.test").header("expect", "100-continue"))
    }

    @Test func multiple103BeforeFinalResponse() throws {
        try interimThenFinal([
            "HTTP/1.1 103 Early Hints\r\nLink: </style.css>; rel=preload\r\n\r\n",
            "HTTP/1.1 103 Early Hints\r\nLink: </script.js>; rel=preload\r\n\r\n",
        ])
    }

    @Test func switchingProtocols101Returned() throws {
        var call = ClientScenario.get("https://q.test").header("upgrade", "websocket").toRecvResponse()
        let input = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n"
        let (used, res) = try call.tryResponse(b(input), allowPartialRedirect: true)
        #expect(used == input.utf8.count)
        let r = try #require(res, "101 Switching Protocols should be returned, not consumed")
        let can = call.canProceed
        #expect(can)
        #expect(r.status == .switchingProtocols)
        #expect(r.headers.values(for: "upgrade").first == "websocket")
        let reasons: [CloseReason]
        switch call.proceed()! {
        case .recvBody(let c): reasons = c.inner.closeReason
        case .redirect(let c): reasons = c.inner.closeReason
        case .cleanup(let c): reasons = c.inner.closeReason
        }
        #expect(reasons.contains(.protocolSwitch), "Connection should be marked with ProtocolSwitch")
    }

    private func responseError(_ input: String) -> HTTP1Error? {
        var call = ClientScenario.get("https://q.test").toRecvResponse()
        return error { () throws(HTTP1Error) in try call.tryResponse(b(input), allowPartialRedirect: false) }
    }

    @Test func duplicateIdenticalContentLengthIsAccepted() throws {
        let input = "HTTP/1.1 200 OK\r\nContent-Length: 42\r\nContent-Length: 042\r\n\r\n"
        var call = ClientScenario.get("https://q.test").toRecvResponse()
        let (used, res) = try call.tryResponse(b(input), allowPartialRedirect: false)
        #expect(used == input.utf8.count)
        #expect(res != nil)
        let can = call.canProceed
        #expect(can)
    }

    @Test func duplicateDifferingContentLengthIsRejected() {
        #expect(responseError("HTTP/1.1 200 OK\r\nContent-Length: 42\r\nContent-Length: 43\r\n\r\n") == .tooManyContentLengthHeaders)
    }

    @Test func contentLengthListWithDifferingValuesIsRejected() {
        #expect(responseError("HTTP/1.1 200 OK\r\nContent-Length: 42, 43\r\n\r\n") == .tooManyContentLengthHeaders)
    }

    @Test func contentLengthWithSignIsRejected() {
        #expect(responseError("HTTP/1.1 200 OK\r\nContent-Length: +42\r\n\r\n") == .badContentLengthHeader)
    }

    @Test func emptyContentLengthIsRejected() {
        #expect(responseError("HTTP/1.1 200 OK\r\nContent-Length:\r\n\r\n") == .badContentLengthHeader)
    }
}
