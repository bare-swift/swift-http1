// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

import HTTP
import Testing

@testable import HTTP1

private func headers(_ count: Int) -> String {
    (0..<count).map { "x-h\($0): v\r\n" }.joined()
}

private func requestError(_ input: String, config: ServerConfig = ServerConfig()) -> HTTP1Error? {
    var reply = Reply(config: config)
    return error { () throws(HTTP1Error) in try reply.tryRequest(b(input)) }
}

private func recvBody(_ head: String, config: ServerConfig = ServerConfig()) -> Reply<ReplyState.RecvBody> {
    var reply = Reply(config: config)
    _ = try! reply.tryRequest(b(head))
    guard case .recvBody(let r)? = reply.proceed() else { fatalError("expected a request body") }
    return r
}

private func recvResponse(config: ClientConfig = ClientConfig()) -> Call<CallState.RecvResponse> {
    var call = Call(request: request("GET", "http://q.test"), config: config).proceed()
    var out: [UInt8] = []
    _ = try! call.write(into: &out, maxBytes: 1024)
    guard case .recvResponse(let r)? = try! call.proceed() else { fatalError("expected RecvResponse") }
    return r
}

/// RFC-0048 D6: limits are configuration with safe defaults.
@Suite struct LimitTests {
    @Test func defaults() {
        #expect(ServerConfig() == ServerConfig(maxHeaders: 128, maxHeadBytes: 65536, maxChunkSizeLineBytes: 20))
        #expect(ClientConfig().maxHeaders == 128)
        #expect(ClientConfig().maxHeadBytes == 65536)
        #expect(ClientConfig().maxChunkSizeLineBytes == 20)
    }

    @Test func serverMaxHeadersDefault() throws {
        // "host" plus 127 more is exactly the limit.
        var reply = Reply()
        let (_, request) = try reply.tryRequest(b("GET / HTTP/1.1\r\nhost: a\r\n" + headers(127) + "\r\n"))
        #expect(request != nil)
        #expect(requestError("GET / HTTP/1.1\r\nhost: a\r\n" + headers(128) + "\r\n") == .tooManyHeaders)
    }

    @Test func serverMaxHeadersConfigured() {
        let config = ServerConfig(maxHeaders: 4)
        #expect(requestError("GET / HTTP/1.1\r\nhost: a\r\n" + headers(4) + "\r\n", config: config) == .tooManyHeaders)
    }

    @Test func clientMaxHeadersConfigured() {
        var call = recvResponse(config: ClientConfig(maxHeaders: 2))
        let input = "HTTP/1.1 200 OK\r\n" + headers(3) + "\r\n"
        #expect(error { () throws(HTTP1Error) in try call.tryResponse(b(input), allowPartialRedirect: false) } == .tooManyHeaders)
    }

    @Test func serverHeadTooLargeComplete() {
        let config = ServerConfig(maxHeadBytes: 64)
        let input = "GET / HTTP/1.1\r\nhost: a\r\nx-long: " + String(repeating: "a", count: 64) + "\r\n\r\n"
        #expect(requestError(input, config: config) == .headTooLarge)
    }

    @Test func serverHeadTooLargePartial() {
        // No end of head yet, but already past the limit: reject without waiting.
        let config = ServerConfig(maxHeadBytes: 64)
        let input = "GET / HTTP/1.1\r\nhost: a\r\nx-long: " + String(repeating: "a", count: 64)
        #expect(requestError(input, config: config) == .headTooLarge)
    }

    @Test func serverHeadAtLimitIsAccepted() throws {
        let head = "GET / HTTP/1.1\r\nhost: a\r\n\r\n"
        var reply = Reply(config: ServerConfig(maxHeadBytes: head.utf8.count))
        let (used, request) = try reply.tryRequest(b(head))
        #expect(used == head.utf8.count)
        #expect(request != nil)
    }

    @Test func serverHeadLimitCountsOnlyTheHead() throws {
        // Body bytes and pipelined requests after the head do not count.
        let head = "POST / HTTP/1.1\r\nhost: a\r\ncontent-length: 100\r\n\r\n"
        var reply = Reply(config: ServerConfig(maxHeadBytes: head.utf8.count))
        let (used, request) = try reply.tryRequest(b(head + String(repeating: "x", count: 100)))
        #expect(used == head.utf8.count)
        #expect(request != nil)
    }

    @Test func serverHeadTooLargeByDefault() {
        let input = "GET / HTTP/1.1\r\nhost: a\r\nx-long: " + String(repeating: "a", count: 65536) + "\r\n\r\n"
        #expect(requestError(input) == .headTooLarge)
    }

    @Test func clientHeadTooLarge() {
        var call = recvResponse(config: ClientConfig(maxHeadBytes: 32))
        let input = "HTTP/1.1 200 OK\r\nx-long: " + String(repeating: "a", count: 32) + "\r\n\r\n"
        #expect(error { () throws(HTTP1Error) in try call.tryResponse(b(input), allowPartialRedirect: false) } == .headTooLarge)
    }

    @Test func serverChunkSizeLineLimit() {
        var reply = recvBody("POST / HTTP/1.1\r\nhost: a\r\ntransfer-encoding: chunked\r\n\r\n")
        var out: [UInt8] = []
        let line = String(repeating: "0", count: 24) + "5\r\nhello\r\n"
        #expect(error { () throws(HTTP1Error) in try reply.read(b(line), into: &out) } == .chunkExpectedCrLf)
    }

    @Test func serverChunkSizeLineLimitWithoutCRLF() {
        // A size line that never ends must not be buffered forever.
        var reply = recvBody("POST / HTTP/1.1\r\nhost: a\r\ntransfer-encoding: chunked\r\n\r\n")
        var out: [UInt8] = []
        let line = String(repeating: "0", count: 64)
        #expect(error { () throws(HTTP1Error) in try reply.read(b(line), into: &out) } == .chunkExpectedCrLf)
    }

    @Test func serverChunkSizeLineConfigured() throws {
        let head = "POST / HTTP/1.1\r\nhost: a\r\ntransfer-encoding: chunked\r\n\r\n"
        var reply = recvBody(head, config: ServerConfig(maxChunkSizeLineBytes: 64))
        var out: [UInt8] = []
        let line = String(repeating: "0", count: 24) + "5\r\nhello\r\n"
        let (used, produced) = try reply.read(b(line), into: &out)
        #expect(used == line.utf8.count)
        #expect(produced == 5)
        #expect(str(out) == "hello")
    }

    @Test func clientChunkSizeLineConfigured() throws {
        var call = recvResponse(config: ClientConfig(maxChunkSizeLineBytes: 8))
        _ = try call.tryResponse(b("HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n"), allowPartialRedirect: false)
        guard case .recvBody(var body)? = call.proceed() else {
            Issue.record("expected RecvBody")
            return
        }
        var out: [UInt8] = []
        #expect(
            error { () throws(HTTP1Error) in try body.read(b("0000000005\r\nhello\r\n"), into: &out) }
                == .chunkExpectedCrLf)
    }

    @Test func pipelinedInputIsLeftWithTheCaller() throws {
        let first = "GET /a HTTP/1.1\r\nhost: a\r\n\r\n"
        let second = "GET /b HTTP/1.1\r\nhost: a\r\n\r\n"
        var reply = Reply()
        let (used, request) = try reply.tryRequest(b(first + second))
        #expect(used == first.utf8.count)
        #expect(request?.uri.path == "/a")
    }
}

/// RFC-0048 D7: each RFC 9112 §6.3 request smuggling rule, plus obsolete line folding.
@Suite struct SmugglingTests {
    @Test func transferEncodingAndContentLengthIsRejected() {
        for input in [
            "POST / HTTP/1.1\r\nhost: a\r\ntransfer-encoding: chunked\r\ncontent-length: 5\r\n\r\n",
            "POST / HTTP/1.1\r\nhost: a\r\ncontent-length: 5\r\ntransfer-encoding: chunked\r\n\r\n",
            "POST / HTTP/1.1\r\nhost: a\r\ncontent-length: 0\r\ntransfer-encoding: gzip, chunked\r\n\r\n",
        ] {
            #expect(requestError(input) == .conflictingBodyHeaders, "\(input.debugDescription)")
        }
    }

    @Test func chunkedNotLastIsRejected() {
        for input in [
            "POST / HTTP/1.1\r\nhost: a\r\ntransfer-encoding: chunked, gzip\r\n\r\n",
            "POST / HTTP/1.1\r\nhost: a\r\ntransfer-encoding: chunked\r\ntransfer-encoding: gzip\r\n\r\n",
            "POST / HTTP/1.1\r\nhost: a\r\ntransfer-encoding: gzip\r\n\r\n",
            "POST / HTTP/1.1\r\nhost: a\r\ntransfer-encoding: xchunked\r\n\r\n",
        ] {
            #expect(requestError(input) == .badTransferEncodingHeader, "\(input.debugDescription)")
        }
    }

    @Test func codingsOtherThanChunkedAreRejected() {
        let input = "POST / HTTP/1.1\r\nhost: a\r\ntransfer-encoding: gzip, chunked\r\n\r\n"
        #expect(requestError(input) == .unsupportedTransferCoding)
    }

    @Test func transferEncodingInHTTP10IsRejected() {
        let input = "POST / HTTP/1.0\r\nhost: a\r\ntransfer-encoding: chunked\r\n\r\n"
        #expect(requestError(input) == .transferEncodingInHTTP10)
    }

    @Test func conflictingContentLengthsAreRejected() {
        for input in [
            "POST / HTTP/1.1\r\nhost: a\r\ncontent-length: 5\r\ncontent-length: 6\r\n\r\n",
            "POST / HTTP/1.1\r\nhost: a\r\ncontent-length: 5, 6\r\n\r\n",
        ] {
            #expect(requestError(input) == .tooManyContentLengthHeaders, "\(input.debugDescription)")
        }
    }

    @Test func matchingContentLengthsAreOneLength() throws {
        // RFC 9110 §8.6: a list of identical values may be treated as one.
        for input in [
            "POST / HTTP/1.1\r\nhost: a\r\ncontent-length: 5\r\ncontent-length: 5\r\n\r\n",
            "POST / HTTP/1.1\r\nhost: a\r\ncontent-length: 5, 5\r\n\r\n",
        ] {
            var reply = Reply()
            _ = try reply.tryRequest(b(input))
            #expect(reply.inner.state.reader?.bodyMode == .lengthDelimited(5), "\(input.debugDescription)")
        }
    }

    @Test func invalidContentLengthIsRejected() {
        for value in ["-5", "+5", "0x5", "5 5", ""] {
            let input = "POST / HTTP/1.1\r\nhost: a\r\ncontent-length: \(value)\r\n\r\n"
            #expect(requestError(input) == .badContentLengthHeader, "\(value.debugDescription)")
        }
    }

    @Test func obsoleteLineFoldingIsRejected() {
        // RFC 9112 §5.2: a server may reject obs-fold with 400. httparse rejects it.
        for input in [
            "GET / HTTP/1.1\r\nhost: a\r\nx-folded: one\r\n two\r\n\r\n",
            "GET / HTTP/1.1\r\nhost: a\r\nx-folded: one\r\n\ttwo\r\n\r\n",
            "POST / HTTP/1.1\r\nhost: a\r\ncontent-length: 5\r\n transfer-encoding: chunked\r\n\r\n",
        ] {
            let err = requestError(input)
            guard case .httpParseFail? = err else {
                Issue.record("expected httpParseFail for \(input.debugDescription), got \(String(describing: err))")
                continue
            }
        }
    }

    @Test func whitespaceBeforeColonIsRejected() {
        // RFC 9112 §5.1: no whitespace between field name and colon.
        let err = requestError("POST / HTTP/1.1\r\nhost: a\r\ntransfer-encoding : chunked\r\n\r\n")
        guard case .httpParseFail? = err else {
            Issue.record("expected httpParseFail, got \(String(describing: err))")
            return
        }
    }

    @Test func chunkedBodyDoesNotLeakIntoNextRequest() throws {
        // The shape HTTPHello got wrong: a chunked body must be consumed as body.
        let head = "POST / HTTP/1.1\r\nhost: a\r\ntransfer-encoding: chunked\r\n\r\n"
        let body = "7\r\nGET /x \r\n0\r\n\r\n"
        let next = "GET /y HTTP/1.1\r\nhost: a\r\n\r\n"
        var reply = recvBody(head)
        var out: [UInt8] = []
        let (used, _) = try reply.read(b(body + next), into: &out)
        #expect(used == body.utf8.count)
        #expect(str(out) == "GET /x ")
        let ended = reply.isEnded
        #expect(ended)
    }

    @Test func responseWithTransferEncodingAndContentLengthUsesChunked() throws {
        // RFC 9112 §6.3 rule 3: Transfer-Encoding overrides Content-Length.
        var call = recvResponse()
        let input = "HTTP/1.1 200 OK\r\ncontent-length: 100\r\ntransfer-encoding: chunked\r\n\r\n"
        _ = try call.tryResponse(b(input), allowPartialRedirect: false)
        guard case .recvBody(let body)? = call.proceed() else {
            Issue.record("expected RecvBody")
            return
        }
        let mode = body.bodyMode
        #expect(mode == .chunked)
    }
}
