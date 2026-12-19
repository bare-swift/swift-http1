// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

import HTTP
import Testing

@testable import HTTP1

/// Port of `server/test/state_send_response.rs`.
@Suite struct ServerSendResponseTests {
    static let manyHeaders = Scenario.get("/path")
        .header("header1", "value1").header("header2", "value2").header("header3", "value3")
        .header("header4", "value4").header("header5", "value5")

    @Test func writeResponse() throws {
        var reply = Scenario.get("/path").toSendResponse()
        var output: [UInt8] = []
        let n = try reply.write(into: &output, maxBytes: 1024)
        #expect(n > 0)
        #expect(str(output).hasPrefix("HTTP/1.1 200 OK\r\n"))
    }

    @Test func shortBuffer() throws {
        var reply = Self.manyHeaders.toSendResponse()
        var output: [UInt8] = []
        let n = try reply.write(into: &output, maxBytes: 20)
        #expect(n > 0)
        #expect(n <= 20)
        var finished = reply.isFinished
        #expect(!finished)
        var output2: [UInt8] = []
        let n2 = try reply.write(into: &output2, maxBytes: 1024)
        #expect(n2 > 0)
        while !reply.isFinished {
            var output3: [UInt8] = []
            _ = try reply.write(into: &output3, maxBytes: 1024)
        }
        finished = reply.isFinished
        #expect(finished)
    }

    @Test func proceedToSendBody() throws {
        var reply = Scenario.get("/path").header("content-type", "text/plain").toSendResponse()
        var output: [UInt8] = []
        while !reply.isFinished { _ = try reply.write(into: &output, maxBytes: 1024) }
        guard case .sendBody = reply.proceed() else {
            Issue.record("Expected SendBody variant")
            return
        }
    }

    @Test func proceedToCleanup() throws {
        var reply = Scenario.head("/path").header("content-type", "text/plain").toSendResponse()
        var output: [UInt8] = []
        while !reply.isFinished { _ = try reply.write(into: &output, maxBytes: 1024) }
        guard case .cleanup = reply.proceed() else {
            Issue.record("Expected Cleanup variant")
            return
        }
    }

    @Test func proceedBeforeFinishedPanics() async {
        await #expect(processExitsWith: .failure) {
            var reply = ServerSendResponseTests.manyHeaders.toSendResponse()
            var output: [UInt8] = []
            _ = try! reply.write(into: &output, maxBytes: 20)
            _ = reply.proceed()
        }
    }

    @Test func bufferOverflow() {
        var reply = Self.manyHeaders.toSendResponse()
        var output: [UInt8] = []
        #expect(error { () throws(HTTP1Error) in try reply.write(into: &output, maxBytes: 0) } == .outputOverflow)
    }
}

/// Port of `server/test/state_send_body.rs`.
@Suite struct ServerSendBodyTests {
    private func sendBody(_ headers: [(String, String)], status: UInt16 = 200) -> Reply<ReplyState.SendBody> {
        Scenario.get("/path").response(response(status, headers)).toSendBody()
    }

    @Test func writeResponseBody() throws {
        var reply = sendBody([("content-length", "13")])
        var output: [UInt8] = []
        let (i, o) = try reply.write(b("Hello, world!"), into: &output, maxBytes: 1024)
        #expect(i == 13)
        #expect(o == 13)
        #expect(str(output) == "Hello, world!")
    }

    @Test func writeChunkedResponseBody() throws {
        var reply = sendBody([("transfer-encoding", "chunked")])
        var output: [UInt8] = []
        let (i, _) = try reply.write(b("Hello, world!"), into: &output, maxBytes: 1024)
        #expect(i == 13)
        let s = str(output)
        #expect(s.hasPrefix("d\r\n"))
        #expect(s.contains("Hello, world!"))
        #expect(s.hasSuffix("\r\n"))
        var chunked = reply.isChunked
        var finished = reply.isFinished
        #expect(chunked)
        #expect(!finished)
        var output2: [UInt8] = []
        let (i2, o2) = try reply.write([], into: &output2, maxBytes: 1024)
        #expect(i2 == 0)
        #expect(o2 > 0)
        finished = reply.isFinished
        chunked = reply.isChunked
        #expect(finished)
    }

    @Test func calculateMaxInput() {
        let sized = sendBody([("content-length", "100")])
        let a = sized.calculateMaxInput(100)
        #expect(a == 100)
        let chunked = sendBody([("transfer-encoding", "chunked")])
        let c = chunked.calculateMaxInput(100)
        #expect(c < 100)
    }

    @Test func proceedToCleanup() throws {
        var reply = sendBody([("content-length", "13")])
        var output: [UInt8] = []
        let (i, _) = try reply.write(b("Hello, world!"), into: &output, maxBytes: 1024)
        #expect(i == 13)
        let finished = reply.isFinished
        #expect(finished)
        _ = reply.proceed()
    }

    @Test func proceedBeforeFinishedPanics() async {
        await #expect(processExitsWith: .failure) {
            let reply = Scenario.get("/path").response(response(200, [("content-length", "100")])).toSendBody()
            _ = reply.proceed()
        }
    }

    @Test func errorWritingAfterFinished() throws {
        var reply = sendBody([("content-length", "13")])
        var output: [UInt8] = []
        _ = try reply.write(b("Hello, world!"), into: &output, maxBytes: 1024)
        let finished = reply.isFinished
        #expect(finished)
        #expect(
            error { () throws(HTTP1Error) in try reply.write(b("More data"), into: &output, maxBytes: 1024) }
                == .bodyContentAfterFinish)
    }

    @Test func errorWritingMoreThanContentLength() {
        var reply = sendBody([("content-length", "10")])
        var output: [UInt8] = []
        #expect(
            error { () throws(HTTP1Error) in try reply.write(b("Hello, world!"), into: &output, maxBytes: 1024) }
                == .bodyLargerThanContentLength)
    }

    @Test func consumeDirectWrite() throws {
        var reply = sendBody([("content-length", "13")])
        try reply.consumeDirectWrite(13)
        let finished = reply.isFinished
        #expect(finished)
    }

    @Test func errorConsumingMoreThanContentLength() {
        var reply = sendBody([("content-length", "10")])
        #expect(error { () throws(HTTP1Error) in try reply.consumeDirectWrite(11) } == .bodyLargerThanContentLength)
    }

    @Test func errorConsumingDirectWriteWithChunked() {
        var reply = sendBody([("transfer-encoding", "chunked")])
        #expect(error { () throws(HTTP1Error) in try reply.consumeDirectWrite(10) } == .bodyIsChunked)
    }

    @Test func chunkedFinishWaitsForOutputCapacity() throws {
        var reply = sendBody([("transfer-encoding", "chunked")])
        var output: [UInt8] = []
        let (i, o) = try reply.write(b("hi"), into: &output, maxBytes: 64)
        #expect(i == 2)
        #expect(o == 7)
        #expect(str(output) == "2\r\nhi\r\n")
        var finished = reply.isFinished
        #expect(!finished)

        var short: [UInt8] = []
        let r1 = try reply.write([], into: &short, maxBytes: 4)
        #expect(r1 == (0, 0))
        finished = reply.isFinished
        #expect(!finished)

        var tail: [UInt8] = []
        let r2 = try reply.write([], into: &tail, maxBytes: 5)
        #expect(r2 == (0, 5))
        #expect(str(tail) == "0\r\n\r\n")
        finished = reply.isFinished
        #expect(finished)
        _ = reply.proceed()
    }
}
