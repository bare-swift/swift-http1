// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

import HTTP
import Testing

@testable import HTTP1

/// Port of `server/test/http10.rs`.
@Suite struct ServerHTTP10Tests {
    struct Exchange {
        var head: String
        var body: [UInt8]
        var mustClose: Bool
        var closeReason: CloseReason?
    }

    private func exchange(_ scenario: Scenario, _ res: ResponseHead, _ body: String) throws -> Exchange {
        var reply = scenario.response(res).toSendResponse()
        var output: [UInt8] = []
        _ = try reply.write(into: &output, maxBytes: 1024)
        let head = str(output)
        let finished = reply.isFinished
        #expect(finished)
        switch reply.proceed() {
        case .cleanup(let c):
            #expect(body.isEmpty, "no SendBody state to send the body in")
            return Exchange(head: head, body: [], mustClose: c.mustCloseConnection, closeReason: c.closeReason)
        case .sendBody(var s):
            var written: [UInt8] = []
            if !body.isEmpty {
                let (i, _) = try s.write(b(body), into: &written, maxBytes: 1024)
                #expect(i == body.utf8.count)
            }
            let (i, _) = try s.write([], into: &written, maxBytes: 1024)
            #expect(i == 0)
            let finished = s.isFinished
            #expect(finished)
            let c = s.proceed()
            return Exchange(head: head, body: written, mustClose: c.mustCloseConnection, closeReason: c.closeReason)
        }
    }

    private func get10(_ connection: String? = nil) -> Scenario {
        var s = Scenario.get("/path").version(.http10)
        if let v = connection { s = s.header("connection", v) }
        return s
    }

    @Test func withoutLengthIsCloseDelimited() throws {
        let ex = try exchange(get10(), response(200), "hello")
        #expect(ex.head == "HTTP/1.0 200 OK\r\n\r\n")
        #expect(str(ex.body) == "hello")
        #expect(ex.mustClose)
        #expect(ex.closeReason?.explanation == "response body is close delimited")
    }

    @Test func keepAliveWithoutLengthCloses() throws {
        let ex = try exchange(get10("keep-alive"), response(200), "hello")
        #expect(ex.head == "HTTP/1.0 200 OK\r\n\r\n")
        #expect(str(ex.body) == "hello")
        #expect(ex.mustClose)
        #expect(ex.closeReason?.explanation == "response body is close delimited")
    }

    @Test func keepAliveWithContentLengthStaysOpen() throws {
        let ex = try exchange(get10("keep-alive"), response(200, [("content-length", "5")]), "hello")
        #expect(ex.head == "HTTP/1.0 200 OK\r\nconnection: keep-alive\r\ncontent-length: 5\r\n\r\n")
        #expect(str(ex.body) == "hello")
        #expect(!ex.mustClose)
    }

    @Test func keepAliveWithServerClose() throws {
        let ex = try exchange(
            get10("keep-alive"), response(200, [("connection", "close"), ("content-length", "5")]), "hello")
        #expect(ex.head == "HTTP/1.0 200 OK\r\nconnection: close\r\ncontent-length: 5\r\n\r\n")
        #expect(ex.mustClose)
    }

    @Test func keepAliveHeaderAlreadyPresentIsNotRepeated() throws {
        let ex = try exchange(
            get10("keep-alive"), response(200, [("connection", "Keep-Alive"), ("content-length", "5")]), "hello")
        #expect(ex.head == "HTTP/1.0 200 OK\r\nconnection: Keep-Alive\r\ncontent-length: 5\r\n\r\n")
        #expect(!ex.mustClose)
    }

    @Test func keepAliveHeadWithoutLengthStaysOpen() throws {
        let ex = try exchange(
            Scenario.head("/path").version(.http10).header("connection", "keep-alive"), response(200), "")
        #expect(ex.head == "HTTP/1.0 200 OK\r\nconnection: keep-alive\r\n\r\n")
        #expect(ex.body.isEmpty)
        #expect(!ex.mustClose)
    }

    @Test func keepAlive204StaysOpen() throws {
        let ex = try exchange(get10("keep-alive"), response(204), "")
        #expect(ex.head == "HTTP/1.0 204 No Content\r\nconnection: keep-alive\r\n\r\n")
        #expect(ex.body.isEmpty)
        #expect(!ex.mustClose)
    }

    @Test func callerTransferEncodingIsDropped() throws {
        let ex = try exchange(get10("keep-alive"), response(200, [("transfer-encoding", "chunked")]), "hello")
        #expect(ex.head == "HTTP/1.0 200 OK\r\n\r\n")
        #expect(str(ex.body) == "hello")
        #expect(ex.mustClose)
    }

    @Test func unsupportedTransferCodingIsRejected() {
        for coding in ["gzip", "gzip, chunked"] {
            let reply = get10().toProvideResponse()
            var err: HTTP1Error?
            do { _ = try reply.provide(response(200, [("transfer-encoding", coding)])) } catch { err = error }
            guard case .badHeader? = err else {
                Issue.record("\(coding): \(String(describing: err))")
                continue
            }
        }
    }

    @Test func closeDelimitedDirectWrite() throws {
        var reply = get10().response(response(200)).toSendBody()
        let chunked = reply.isChunked
        let maxInput = reply.calculateMaxInput(123)
        #expect(!chunked)
        #expect(maxInput == 123)
        try reply.consumeDirectWrite(1_000_000)
        var finished = reply.isFinished
        #expect(!finished)
        var output: [UInt8] = []
        let r = try reply.write([], into: &output, maxBytes: 16)
        #expect(r == (0, 0))
        finished = reply.isFinished
        #expect(finished)
        let cleanup = reply.proceed()
        let mustClose = cleanup.mustCloseConnection
        #expect(mustClose)
    }

    @Test func closeDelimitedDirectWriteAfterFinishIsRejected() throws {
        var reply = get10().response(response(200)).toSendBody()
        var output: [UInt8] = []
        _ = try reply.write([], into: &output, maxBytes: 0)
        #expect(error { () throws(HTTP1Error) in try reply.consumeDirectWrite(1) } == .bodyContentAfterFinish)
    }

    @Test func http11WithoutLengthIsStillChunked() throws {
        let ex = try exchange(.get("/path"), response(200), "hello")
        #expect(ex.head == "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n")
        #expect(str(ex.body) == "5\r\nhello\r\n0\r\n\r\n")
        #expect(!ex.mustClose)
    }

    @Test func keepAliveResponseConnectionCloseTokenCloses() throws {
        let ex = try exchange(
            get10("keep-alive"), response(200, [("connection", "upgrade, Close"), ("content-length", "5")]), "hello")
        #expect(ex.mustClose)
        #expect(!ex.head.contains("connection: keep-alive\r\n"))
    }

    @Test func closeDelimitedResponseDoesNotAdvertiseKeepAlive() throws {
        let ex = try exchange(get10("keep-alive"), response(200, [("connection", "keep-alive")]), "hello")
        #expect(ex.mustClose)
        #expect(!ex.head.contains("connection: keep-alive"))
    }

    @Test func closeDelimitedResponsePreservesOtherConnectionTokens() throws {
        let ex = try exchange(
            get10("keep-alive"), response(200, [("connection", "upgrade, Keep-Alive"), ("connection", "other")]), "hello")
        #expect(ex.mustClose)
        #expect(ex.head.contains("connection: upgrade\r\n"))
        #expect(ex.head.contains("connection: other\r\n"))
        #expect(!ex.head.lowercased().contains("keep-alive"))
    }
}
