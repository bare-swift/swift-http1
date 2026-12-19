// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

import HTTP
import Testing

@testable import HTTP1

/// Port of the unit tests in `client/mod.rs`.
@Suite struct ClientFlowTests {
    private func sendRequest(_ req: RequestHead) -> Call<CallState.SendRequest> {
        Call(request: req).proceed()
    }

    private func toSendBody(_ call: consuming Call<CallState.SendRequest>) throws -> Call<CallState.SendBody> {
        guard case .sendBody(let c)? = try call.proceed() else { throw HTTP1Error.httpParseFail("Expected SendBody") }
        return c
    }

    @Test func getSimple() throws {
        var call = sendRequest(request("GET", "http://foo.test/page", [("content-length", "0")]))
        #expect(try writeHead(&call) == "GET /page HTTP/1.1\r\nhost: foo.test\r\ncontent-length: 0\r\n\r\n")
        // GET has no body (explicitly defined by content-length too): straight to RecvResponse.
        guard case .recvResponse? = try call.proceed() else {
            Issue.record("Expected RecvResponse")
            return
        }
    }

    @Test func headSimple() throws {
        var call = sendRequest(request("HEAD", "http://foo.test/page"))
        #expect(try writeHead(&call) == "HEAD /page HTTP/1.1\r\nhost: foo.test\r\n\r\n")
    }

    @Test func headWithoutBody() throws {
        var call = sendRequest(request("HEAD", "http://foo.test/page"))
        _ = try writeHead(&call)
        let can = call.canProceed
        #expect(can)
        guard case .recvResponse? = try call.proceed() else {
            Issue.record("Expected RecvResponse")
            return
        }
    }

    @Test func headWithBodyDespiteMethod() throws {
        var prepare = Call(request: request("HEAD", "http://foo.fest/page", [("transfer-encoding", "chunked")]))
        prepare.forceSendBody()
        var call = prepare.proceed()
        _ = try writeHead(&call)
        let can = call.canProceed
        #expect(can)
        var body = try toSendBody(call)
        var out: [UInt8] = []
        let (i, n) = try body.write([], into: &out, maxBytes: 1024)
        #expect(i == 0)
        #expect(n == 5)  // "0\r\n\r\n" for chunked encoding
        let done = body.canProceed
        #expect(done)
    }

    @Test func postSimple() throws {
        var call = sendRequest(request("POST", "http://f.test/page", [("content-length", "5")]))
        var out: [UInt8] = []
        _ = try call.write(into: &out, maxBytes: 1024)
        let can = call.canProceed
        #expect(can)
        var body = try toSendBody(call)
        let (i, _) = try body.write(b("hallo"), into: &out, maxBytes: 1024)
        #expect(i == 5)
        #expect(str(out) == "POST /page HTTP/1.1\r\nhost: f.test\r\ncontent-length: 5\r\n\r\nhallo")
    }

    @Test func postSmallOutput() throws {
        var call = sendRequest(request("POST", "http://f.test/page", [("content-length", "5")]))
        var can = false
        #expect(try writeHead(&call, maxBytes: 25) == "POST /page HTTP/1.1\r\n")
        can = call.canProceed
        #expect(!can)
        #expect(try writeHead(&call, maxBytes: 20) == "host: f.test\r\n")
        can = call.canProceed
        #expect(!can)
        #expect(try writeHead(&call, maxBytes: 21) == "content-length: 5\r\n\r\n")
        can = call.canProceed
        #expect(can)
        var body = try toSendBody(call)
        var out: [UInt8] = []
        let (i, n) = try body.write(b("hallo"), into: &out, maxBytes: 25)
        #expect(n == 5)
        #expect(i == 5)
        #expect(str(out) == "hallo")
        can = body.canProceed
        #expect(can)
    }

    @Test func postWithShortContentLength() throws {
        var call = sendRequest(request("POST", "http://f.test/page", [("content-length", "2")]))
        _ = try writeHead(&call)
        var body = try toSendBody(call)
        var out: [UInt8] = []
        #expect(error { () throws(HTTP1Error) in try body.write(b("hallo"), into: &out, maxBytes: 1024) } == .bodyLargerThanContentLength)
        #expect(error { () throws(HTTP1Error) in try body.write(b("ha"), into: &out, maxBytes: 1024) } == nil)
        let can = body.canProceed
        #expect(can)
    }

    @Test func postWithShortBodyInput() throws {
        var call = sendRequest(request("POST", "http://f.test/page", [("content-length", "5")]))
        var out: [UInt8] = []
        _ = try call.write(into: &out, maxBytes: 1024)
        var body = try toSendBody(call)
        let (i1, _) = try body.write(b("ha"), into: &out, maxBytes: 1024)
        #expect(i1 == 2)
        let (i2, _) = try body.write(b("ha"), into: &out, maxBytes: 1024)
        #expect(i2 == 2)
        #expect(str(out) == "POST /page HTTP/1.1\r\nhost: f.test\r\ncontent-length: 5\r\n\r\nhaha")
        var can = body.canProceed
        #expect(!can)
        #expect(error { () throws(HTTP1Error) in try body.write(b("llo"), into: &out, maxBytes: 1024) } == .bodyLargerThanContentLength)
        let (i3, _) = try body.write(b("l"), into: &out, maxBytes: 1024)
        #expect(i3 == 1)
        #expect(str(out) == "POST /page HTTP/1.1\r\nhost: f.test\r\ncontent-length: 5\r\n\r\nhahal")
        can = body.canProceed
        #expect(can)
    }

    @Test func postWithChunked() throws {
        var call = sendRequest(request("POST", "http://f.test/page", [("transfer-encoding", "chunked")]))
        var out: [UInt8] = []
        _ = try call.write(into: &out, maxBytes: 1024)
        var body = try toSendBody(call)
        let (i1, _) = try body.write(b("hallo"), into: &out, maxBytes: 1024)
        let (i2, _) = try body.write(b("hallo"), into: &out, maxBytes: 1024)
        let (i3, _) = try body.write([], into: &out, maxBytes: 1024)
        #expect(i1 == 5 && i2 == 5 && i3 == 0)
        #expect(
            str(out)
                == "POST /page HTTP/1.1\r\nhost: f.test\r\ntransfer-encoding: chunked\r\n\r\n5\r\nhallo\r\n5\r\nhallo\r\n0\r\n\r\n")
        let can = body.canProceed
        #expect(can)
    }

    @Test func postWithoutBody() throws {
        var call = sendRequest(request("POST", "http://foo.test/page"))
        _ = try writeHead(&call)
        var body = try toSendBody(call)
        var can = body.canProceed
        #expect(!can)
        var out: [UInt8] = []
        let (i, n) = try body.write([], into: &out, maxBytes: 1024)
        #expect(i == 0)
        #expect(n == 5)  // "0\r\n\r\n" for chunked encoding
        can = body.canProceed
        #expect(can)
    }

    @Test func postStreaming() throws {
        var call = sendRequest(request("POST", "http://f.test/page"))
        var out: [UInt8] = []
        let n1 = try call.write(into: &out, maxBytes: 1024)
        var body = try toSendBody(call)
        let (i2, n2) = try body.write(b("hallo"), into: &out, maxBytes: 1024)
        let (i3, n3) = try body.write([], into: &out, maxBytes: 1024)
        #expect(i2 == 5)
        #expect(n1 == 65)
        #expect(n2 == 10)
        #expect(i3 == 0)
        #expect(n3 == 5)
        #expect(
            str(out) == "POST /page HTTP/1.1\r\nhost: f.test\r\ntransfer-encoding: chunked\r\n\r\n5\r\nhallo\r\n0\r\n\r\n")
    }

    @Test func postStreamingWithSize() throws {
        var call = sendRequest(request("POST", "http://f.test/page", [("content-length", "5")]))
        var out: [UInt8] = []
        _ = try call.write(into: &out, maxBytes: 1024)
        var body = try toSendBody(call)
        let (i1, n1) = try body.write(b("hallo"), into: &out, maxBytes: 1024)
        #expect(i1 == 5)
        #expect(n1 == 5)
        let can = body.canProceed
        #expect(can)
        #expect(error { () throws(HTTP1Error) in try body.write(b("hallo"), into: &out, maxBytes: 1024) } == .bodyContentAfterFinish)
        #expect(str(out) == "POST /page HTTP/1.1\r\nhost: f.test\r\ncontent-length: 5\r\n\r\nhallo")
    }

    @Test func postStreamingAfterEnd() throws {
        var call = sendRequest(request("POST", "http://f.test/page"))
        var out: [UInt8] = []
        _ = try call.write(into: &out, maxBytes: 1024)
        var body = try toSendBody(call)
        _ = try body.write(b("hallo"), into: &out, maxBytes: 1024)
        _ = try body.write([], into: &out, maxBytes: 1024)
        #expect(error { () throws(HTTP1Error) in try body.write(b("after end"), into: &out, maxBytes: 1024) } == .bodyContentAfterFinish)
    }

    @Test func postStreamingTooMuch() throws {
        var call = sendRequest(request("POST", "http://f.test/page", [("content-length", "5")]))
        var out: [UInt8] = []
        _ = try call.write(into: &out, maxBytes: 1024)
        var body = try toSendBody(call)
        let (i1, n1) = try body.write(b("hallo"), into: &out, maxBytes: 1024)
        #expect(i1 == 5 && n1 == 5)
        #expect(error { () throws(HTTP1Error) in try body.write(b("hallo"), into: &out, maxBytes: 1024) } == .bodyContentAfterFinish)
        #expect(str(out) == "POST /page HTTP/1.1\r\nhost: f.test\r\ncontent-length: 5\r\n\r\nhallo")
    }

    @Test func usernamePasswordURI() throws {
        var call = sendRequest(request("GET", "http://martin:secret@f.test/page"))
        #expect(try writeHead(&call) == "GET /page HTTP/1.1\r\nhost: f.test\r\nauthorization: Basic bWFydGluOnNlY3JldA==\r\n\r\n")
    }

    @Test func usernameURI() throws {
        var call = sendRequest(request("GET", "http://martin@f.test/page"))
        #expect(try writeHead(&call) == "GET /page HTTP/1.1\r\nhost: f.test\r\nauthorization: Basic bWFydGluOg==\r\n\r\n")
    }

    @Test func passwordURI() throws {
        var call = sendRequest(request("GET", "http://:secret@f.test/page"))
        #expect(try writeHead(&call) == "GET /page HTTP/1.1\r\nhost: f.test\r\nauthorization: Basic OnNlY3JldA==\r\n\r\n")
    }

    @Test func overrideAuthHeader() throws {
        var call = sendRequest(request("GET", "http://martin:secret@f.test/page", [("authorization", "meh meh meh")]))
        #expect(try writeHead(&call) == "GET /page HTTP/1.1\r\nhost: f.test\r\nauthorization: meh meh meh\r\n\r\n")
    }

    @Test func nonStandardPort() throws {
        var call = sendRequest(request("GET", "http://f.test:8080/page"))
        #expect(try writeHead(&call) == "GET /page HTTP/1.1\r\nhost: f.test:8080\r\n\r\n")
    }

    @Test func nonStandardMethodNotAllowed() {
        var call = sendRequest(request("FNORD", "http://f.test:8080/page"))
        #expect(error { () throws(HTTP1Error) in try writeHead(&call) } == .methodVersionMismatch(try! Method("FNORD"), .http11))
    }

    @Test func nonStandardMethodWhenAllowed() throws {
        var prepare = Call(request: request("FNORD", "http://f.test:8080/page"))
        prepare.allowNonStandardMethods(true)
        var call = prepare.proceed()
        #expect(try writeHead(&call) == "FNORD /page HTTP/1.1\r\nhost: f.test:8080\r\n\r\n")
    }

    @Test func connect() throws {
        var call = sendRequest(request("CONNECT", "http://example.com:80"))
        #expect(try writeHead(&call) == "CONNECT example.com:80 HTTP/1.1\r\nhost: example.com:80\r\n\r\n")
        guard case .recvResponse(var recv)? = try call.proceed() else {
            Issue.record("Expected RecvResponse state")
            return
        }
        let (n, res) = try recv.tryResponse(b("HTTP/1.1 200 OK\r\n\r\n"), allowPartialRedirect: false)
        #expect(n == 19)
        let r = try #require(res)
        #expect(r.headers.isEmpty)
        guard case .cleanup? = recv.proceed() else {
            Issue.record("Expected Cleanup state")
            return
        }
    }

    @Test func connectReadBody() throws {
        var call = sendRequest(request("CONNECT", "http://example.com:80"))
        #expect(try writeHead(&call) == "CONNECT example.com:80 HTTP/1.1\r\nhost: example.com:80\r\n\r\n")
        guard case .recvResponse(var recv)? = try call.proceed() else {
            Issue.record("Expected RecvResponse state")
            return
        }
        recv.forceRecvBody()
        let (_, res) = try recv.tryResponse(b("HTTP/1.1 200 OK\r\ncontent-length: 1024\r\n\r\n"), allowPartialRedirect: false)
        #expect(res != nil)
        guard case .recvBody? = recv.proceed() else {
            Issue.record("Expected RecvBody state")
            return
        }
    }

    @Test func connectSendBodyFails() {
        var call = sendRequest(request("CONNECT", "http://example.com:80", [("content-length", "1024")]))
        #expect(error { () throws(HTTP1Error) in try writeHead(&call) } != nil, "no body allowed on CONNECT request")
    }

    @Test func connectSendBodyWithFootgun() throws {
        var prepare = Call(request: request("CONNECT", "http://example.com:80", [("content-length", "1024")]))
        prepare.forceSendBody()
        var call = prepare.proceed()
        #expect(
            try writeHead(&call)
                == "CONNECT example.com:80 HTTP/1.1\r\nhost: example.com:80\r\ncontent-length: 1024\r\n\r\n")
        guard case .sendBody? = try call.proceed() else {
            Issue.record("Expected SendBody state")
            return
        }
    }

    @Test func queryNoSlash() throws {
        var call = sendRequest(request("GET", "http://foo.test?query=foo"))
        #expect(try writeHead(&call) == "GET /?query=foo HTTP/1.1\r\nhost: foo.test\r\n\r\n")
    }

    /// The crate's `ensure_reasonable_stack_sizes`, with Swift layouts. The
    /// heads hold references, so the state stays small.
    @Test func reasonableSizes() {
        #expect(MemoryLayout<CallInner>.size <= 600)
        #expect(MemoryLayout<ReplyInner>.size <= 600)
    }
}
