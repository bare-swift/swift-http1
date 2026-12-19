// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

import HTTP
import Testing

@testable import HTTP1

/// Port of `server/test/state_send_100.rs`.
@Suite struct ServerSend100Tests {
    let scenario = Scenario.post("/path").header("expect", "100-continue").header("transfer-encoding", "chunked")

    @Test func accept100Continue() throws {
        let reply = scenario.toSend100()
        var output: [UInt8] = []
        let next = try reply.accept(into: &output, maxBytes: 1024)
        #expect(output.count == 25)
        #expect(str(output) == "HTTP/1.1 100 Continue\r\n\r\n")
        let hasReader = next.inner.state.reader != nil
        #expect(hasReader)
    }

    @Test func reject100Continue() {
        let reply = scenario.toSend100().reject()
        let rejected = reply.inner.expect100Reject
        #expect(rejected)
    }

    @Test func shortBuffer() {
        let reply = scenario.toSend100()
        var output: [UInt8] = []
        var err: HTTP1Error?
        do {
            _ = try reply.accept(into: &output, maxBytes: 10)
        } catch {
            err = error
        }
        #expect(err == .outputOverflow)
        #expect(output.isEmpty)
    }
}

/// Port of `server/test/state_recv_body.rs`.
@Suite struct ServerRecvBodyTests {
    @Test func readContentLengthBody() throws {
        var reply = Scenario.post("/path").requestBody("hello world", chunked: false).toRecvBody()
        var output: [UInt8] = []
        let (i, o) = try reply.read(b("hello world"), into: &output, maxBytes: 1024)
        #expect(i == 11)
        #expect(o == 11)
        #expect(str(output) == "hello world")
        let ended = reply.isEnded
        #expect(ended)
    }

    @Test func readChunkedBody() throws {
        var reply = Scenario.post("/path").requestBody("hello world", chunked: true).toRecvBody()
        var output: [UInt8] = []
        let (i, o) = try reply.read(b("b\r\nhello world\r\n0\r\n\r\n"), into: &output, maxBytes: 1024)
        #expect(i == 21)
        #expect(o == 11)
        #expect(str(output) == "hello world")
        let ended = reply.isEnded
        #expect(ended)
    }

    @Test func readChunkedBodyInParts() throws {
        var reply = Scenario.post("/path").requestBody("hello world", chunked: true).toRecvBody()
        reply.stopOnChunkBoundary(true)
        var output: [UInt8] = []

        let (i1, o1) = try reply.read(b("5\r\nhello\r\n"), into: &output, maxBytes: 1024)
        #expect(i1 == 10)
        #expect(o1 == 5)
        #expect(str(output) == "hello")
        var boundary = reply.isOnChunkBoundary
        var ended = reply.isEnded
        #expect(boundary)
        #expect(!ended)

        let (i2, o2) = try reply.read(b("6\r\n world\r\n"), into: &output, maxBytes: 1024 - o1)
        #expect(i2 == 11)
        #expect(o2 == 6)
        #expect(str(Array(output[o1...])) == " world")
        boundary = reply.isOnChunkBoundary
        ended = reply.isEnded
        #expect(boundary)
        #expect(!ended)

        let (i3, o3) = try reply.read(b("0\r\n\r\n"), into: &output, maxBytes: 1024 - o1 - o2)
        #expect(i3 == 5)
        #expect(o3 == 0)
        ended = reply.isEnded
        #expect(ended)
    }

    @Test func proceedToProvideResponse() throws {
        var reply = Scenario.post("/path").requestBody("hello", chunked: false).toRecvBody()
        var output: [UInt8] = []
        _ = try reply.read(b("hello"), into: &output, maxBytes: 1024)
        let ended = reply.isEnded
        #expect(ended)
        let next = reply.proceed()
        let hasReader = next.inner.state.reader != nil
        #expect(hasReader)
    }

    @Test func proceedBeforeBodyEnded() async {
        await #expect(processExitsWith: .failure) {
            var reply = Scenario.post("/path").requestBody("hello world", chunked: false).toRecvBody()
            var output: [UInt8] = []
            _ = try! reply.read(b("hello"), into: &output, maxBytes: 1024)
            _ = reply.proceed()
        }
    }

    @Test func readAfterEnd() throws {
        var reply = Scenario.post("/path").requestBody("hello", chunked: false).toRecvBody()
        var output: [UInt8] = []
        _ = try reply.read(b("hello"), into: &output, maxBytes: 1024)
        let ended = reply.isEnded
        #expect(ended)
        let (i, o) = try reply.read(b("more data"), into: &output, maxBytes: 1024)
        #expect(i == 0)
        #expect(o == 0)
    }

    @Test func consumeDirectRead() throws {
        var reply = Scenario.post("/").requestBody("hello", chunked: false).toRecvBody()
        var remaining = reply.remaining
        #expect(remaining == 5)
        try reply.consumeDirectRead(0)
        #expect(error { () throws(HTTP1Error) in try reply.consumeDirectRead(6) } == .bodyLargerThanContentLength)
        remaining = reply.remaining
        #expect(remaining == 5)
        try reply.consumeDirectRead(2)
        remaining = reply.remaining
        #expect(remaining == 3)
        var ended = reply.isEnded
        #expect(!ended)

        var out: [UInt8] = []
        let (i, o) = try reply.read(b("lloNEXT"), into: &out, maxBytes: 8)
        #expect(i == 3 && o == 3)
        remaining = reply.remaining
        #expect(remaining == 0)
        try reply.consumeDirectRead(0)
        #expect(error { () throws(HTTP1Error) in try reply.consumeDirectRead(1) } == .bodyLargerThanContentLength)
        ended = reply.isEnded
        #expect(ended)
        _ = reply.proceed()
    }

    @Test func directReadAfterBufferedRead() throws {
        var reply = Scenario.post("/").requestBody("hello", chunked: false).toRecvBody()
        var out: [UInt8] = []
        _ = try reply.read(b("he"), into: &out, maxBytes: 2)
        try reply.consumeDirectRead(3)
        let ended = reply.isEnded
        #expect(ended)
        _ = reply.proceed()
    }

    @Test func directReadRejectsChunked() {
        var reply = Scenario.post("/").requestBody("hello", chunked: true).toRecvBody()
        let remaining = reply.remaining
        #expect(remaining == nil)
        #expect(error { () throws(HTTP1Error) in try reply.consumeDirectRead(0) } == .bodyIsChunked)
        #expect(error { () throws(HTTP1Error) in try reply.consumeDirectRead(5) } == .bodyIsChunked)
        let ended = reply.isEnded
        #expect(!ended)
    }

    @Test func abandonUnreadBody() throws {
        for chunked in [false, true] {
            for expect in [false, true] {
                for partial in [false, true] {
                    var scenario = Scenario.post("/").requestBody("hello", chunked: chunked)
                    if expect { scenario = scenario.header("expect", "100-continue") }
                    var reply = scenario.toRecvBody()
                    if partial {
                        var out: [UInt8] = []
                        _ = try reply.read(chunked ? b("5\r\nhe") : b("he"), into: &out, maxBytes: 16)
                    }
                    var send = try reply.abandon().provide(response(200, [("content-length", "0")]))
                    var out: [UInt8] = []
                    _ = try send.write(into: &out, maxBytes: 1024)
                    guard case .cleanup(let cleanup) = send.proceed() else {
                        Issue.record("expected cleanup")
                        continue
                    }
                    let mustClose = cleanup.mustCloseConnection
                    let reasons = cleanup.inner.closeReason.reasons
                    #expect(mustClose)
                    #expect(reasons.contains(.unreadRequestBody))
                }
            }
        }
    }

    @Test func abandonCompletedBodyAllowsReuse() throws {
        var reply = Scenario.post("/").requestBody("hi", chunked: false).toRecvBody()
        var out: [UInt8] = []
        _ = try reply.read(b("hi"), into: &out, maxBytes: 2)
        let next = reply.abandon()
        let empty = next.inner.closeReason.isEmpty
        #expect(empty)
    }

    @Test func abandonWithEveryCloseReason() throws {
        let scenario = Scenario.post("/").version(.http10).header("connection", "close").requestBody("hello", chunked: false)
        let reply = try scenario.toRecvBody().abandon().provide(response(413, [("connection", "close")]))
        let count = reply.inner.closeReason.reasons.count
        #expect(count == 4)
    }
}
