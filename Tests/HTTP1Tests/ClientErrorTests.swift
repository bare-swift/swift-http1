// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

import HTTP
import HTTPParse
import Testing

@testable import HTTP1

/// Port of `error.rs` `tests_client`: one test per error case a client can hit.
@Suite struct ClientErrorTests {
    private func sendRequest(_ head: RequestHead) -> Call<CallState.SendRequest> {
        Call(request: head).proceed()
    }

    private func writeError(_ head: RequestHead, maxBytes: Int = 1024) -> HTTP1Error? {
        var call = sendRequest(head)
        var out: [UInt8] = []
        return error { () throws(HTTP1Error) in try call.write(into: &out, maxBytes: maxBytes) }
    }

    private func rawHeader(_ name: String, _ bytes: [UInt8]) -> RequestHead {
        var head = request("GET", "http://example.com")
        _ = head.headers.append(try! HeaderValue(bytes: bytes), for: try! HeaderName(name))
        return head
    }

    private func recvResponse() -> Call<CallState.RecvResponse> {
        var call = sendRequest(request("GET", "http://example.com"))
        var out: [UInt8] = []
        _ = try! call.write(into: &out, maxBytes: 1024)
        guard case .recvResponse(let r)? = try! call.proceed() else { fatalError("Expected RecvResponse") }
        return r
    }

    private func sendBody(_ head: RequestHead) -> Call<CallState.SendBody> {
        var call = sendRequest(head)
        var out: [UInt8] = []
        _ = try! call.write(into: &out, maxBytes: 1024)
        guard case .sendBody(let s)? = try! call.proceed() else { fatalError("Expected SendBody") }
        return s
    }

    private func redirect(_ response: [UInt8]) throws(HTTP1Error) -> Call<CallState.Redirect> {
        var call = recvResponse()
        _ = try call.tryResponse(response[...], allowPartialRedirect: false)
        switch call.proceed() {
        case .redirect(let r)?:
            return r
        case .recvBody(let b)?:
            guard case .redirect(let r)? = b.proceed() else { fatalError("Expected redirect") }
            return r
        default:
            fatalError("Expected redirect")
        }
    }

    private func chunkError(_ data: [UInt8]) -> HTTP1Error? {
        var call = recvResponse()
        _ = try! call.tryResponse(b("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n"), allowPartialRedirect: false)
        guard case .recvBody(var body)? = call.proceed() else { fatalError("Expected RecvBody") }
        var out: [UInt8] = []
        return error { () throws(HTTP1Error) in try body.read(data[...], into: &out, maxBytes: 1024) }
    }

    @Test func badHeader() {
        var call = Call(request: request("GET", "http://example.com"))
        let err = error { () throws(HTTP1Error) in try call.header("Invalid\0Header", "value") }
        guard case .badHeader? = err else {
            Issue.record("expected badHeader, got \(String(describing: err))")
            return
        }
    }

    @Test func unsupportedVersion() {
        #expect(writeError(request("GET", "http://example.com", version: .http2)) == .unsupportedVersion)
    }

    @Test func methodVersionMismatch() {
        #expect(
            writeError(request("TRACE", "http://example.com", version: .http10))
                == .methodVersionMismatch(try! Method("TRACE"), .http10))
    }

    @Test func tooManyHostHeaders() {
        let head = request("GET", "http://example.com", [("Host", "example.com"), ("Host", "another-example.com")])
        #expect(writeError(head) == .tooManyHostHeaders)
    }

    @Test func signedContentLengthHeader() {
        #expect(writeError(request("GET", "http://example.com", [("Content-Length", "+10")])) == .badContentLengthHeader)
    }

    @Test func listContentLengthHeader() {
        let err = writeError(request("GET", "http://example.com", [("Content-Length", "42, 42")]))
        #expect(err == .badContentLengthHeader || err == .tooManyContentLengthHeaders)
    }

    @Test func tooManyContentLengthHeaders() {
        let head = request("GET", "http://example.com", [("Content-Length", "10"), ("Content-Length", "20")])
        #expect(writeError(head) == .tooManyContentLengthHeaders)
    }

    @Test func badHostHeader() {
        #expect(writeError(rawHeader("Host", [0xFF, 0xFE])) == .badHostHeader)
    }

    @Test func badAuthorizationHeader() {
        #expect(writeError(rawHeader("Authorization", [0xFF, 0xFE])) == .badAuthorizationHeader)
    }

    @Test func badContentLengthHeader() {
        let head = request("GET", "http://example.com", [("Content-Length", "not-a-number")])
        #expect(writeError(head) == .badContentLengthHeader)
    }

    @Test func outputOverflow() {
        let head = request("GET", "http://example.com", [("x-long-header", String(repeating: "a", count: 100))])
        #expect(writeError(head, maxBytes: 10) == .outputOverflow)
    }

    @Test func chunkLenNotASCII() {
        #expect(chunkError([0xFF] + Array("\r\ndata\r\n".utf8)) == .chunkLenNotASCII)
    }

    @Test func chunkLenNotANumber() {
        #expect(chunkError(Array("xyz\r\ndata\r\n".utf8)) == .chunkLenNotANumber)
    }

    @Test func chunkExpectedCrLf() {
        #expect(chunkError(Array("5abcdefghijabcdefghijabcdefghij\r\n".utf8)) == .chunkExpectedCrLf)
    }

    @Test func bodyContentAfterFinish() throws {
        var call = sendBody(request("POST", "http://example.com"))
        var out: [UInt8] = []
        _ = try call.write(b("data"), into: &out, maxBytes: 1024)
        _ = try call.write([], into: &out, maxBytes: 1024)
        #expect(
            error { () throws(HTTP1Error) in try call.write(b("more data"), into: &out, maxBytes: 1024) }
                == .bodyContentAfterFinish)
    }

    @Test func bodyLargerThanContentLength() {
        var call = sendBody(request("POST", "http://example.com", [("content-length", "5")]))
        var out: [UInt8] = []
        #expect(
            error { () throws(HTTP1Error) in try call.write(b("too much data"), into: &out, maxBytes: 1024) }
                == .bodyLargerThanContentLength)
    }

    @Test func httpParseFail() {
        var call = recvResponse()
        let err = error { () throws(HTTP1Error) in
            try call.tryResponse(b("HTTP/1.1200 OK\r\n\r\n"), allowPartialRedirect: false)
        }
        guard case .httpParseFail? = err else {
            Issue.record("expected httpParseFail, got \(String(describing: err))")
            return
        }
    }

    @Test func httpParseTooManyHeaders() {
        var call = recvResponse()
        var res = "HTTP/1.1 200 OK\r\n"
        for i in 0..<1000 { res += "X-Header-\(i): value\r\n" }
        res += "\r\n"
        #expect(
            error { () throws(HTTP1Error) in try call.tryResponse(b(res), allowPartialRedirect: false) }
                == .tooManyHeaders)
    }

    @Test func noLocationHeader() throws {
        var call = try redirect(Array("HTTP/1.1 302 Found\r\n\r\n".utf8))
        let err = error { () throws(HTTP1Error) in try call.asNewCall(.never) }
        #expect(err == .noLocationHeader)
    }

    @Test func badLocationHeader() throws {
        var call = try redirect(Array("HTTP/1.1 302 Found\r\nLocation: ".utf8) + [0xFF] + Array("\r\n\r\n".utf8))
        let err = error { () throws(HTTP1Error) in try call.asNewCall(.never) }
        guard case .badLocationHeader? = err else {
            Issue.record("expected badLocationHeader, got \(String(describing: err))")
            return
        }
    }

    @Test func continueWithHeadersIsAccepted() throws {
        var call = recvResponse()
        let res = "HTTP/1.1 100 Continue\r\nAlt-Svc: h3=\":443\"; ma=2592000\r\n\r\n"
        let (n, response) = try call.tryResponse(b(res), allowPartialRedirect: false)
        #expect(n == res.utf8.count)
        #expect(response == nil, "100 Continue is consumed, not returned")
    }

    @Test func bodyIsChunked() {
        var call = sendBody(request("POST", "http://example.com", [("transfer-encoding", "chunked")]))
        #expect(error { () throws(HTTP1Error) in try call.consumeDirectWrite(5) } == .bodyIsChunked)
    }

    @Test func fromHTTParseError() {
        guard case .httpParseFail = HTTP1Parser.map(.headerName) else {
            Issue.record("Not HTTP1Error.httpParseFail")
            return
        }
    }
}
