// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

import HTTP
import Testing

@testable import HTTP1

/// Port of the unit tests in `server/mod.rs`.
@Suite struct ServerFlowTests {
    @Test func getSimple() throws {
        var reply = Reply()
        let (used, request) = try reply.tryRequest(b("GET /page HTTP/1.1\r\nhost: test.local\r\n\r\n"))
        let r = try #require(request)
        #expect(used == 40)
        #expect(r.method == "GET")
        #expect(r.uri.path == "/page")

        guard case .provideResponse(let provide)? = reply.proceed() else {
            Issue.record("Expected ProvideResponse state")
            return
        }
        var send = try provide.provide(response(200, [("content-type", "text/plain")]))
        var output: [UInt8] = []
        _ = try send.write(into: &output, maxBytes: 1024)
        #expect(str(output) == "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\ncontent-type: text/plain\r\n\r\n")
    }

    @Test func postWith100Continue() throws {
        var reply = Reply()
        let (used, request) = try reply.tryRequest(
            b("POST /upload HTTP/1.1\r\nhost: test.local\r\nexpect: 100-continue\r\ntransfer-encoding: chunked\r\n\r\n"))
        let r = try #require(request)
        #expect(used == 93)
        #expect(r.method == "POST")
        #expect(r.uri.path == "/upload")
        #expect(r.headers.values(for: .expect).first == "100-continue")

        guard case .send100(let send100)? = reply.proceed() else {
            Issue.record("Expected Send100 state")
            return
        }
        var output: [UInt8] = []
        var body = try send100.accept(into: &output, maxBytes: 1024)
        #expect(str(output) == "HTTP/1.1 100 Continue\r\n\r\n")

        var buf: [UInt8] = []
        let (i1, o1) = try body.read(b("5\r\nhello\r\n"), into: &buf, maxBytes: 1024)
        #expect(i1 == 10)
        #expect(str(Array(buf[..<o1])) == "hello")
        let (i2, o2) = try body.read(b("0\r\n\r\n"), into: &buf, maxBytes: 1024 - 5)
        #expect(i2 == 5)
        #expect(o2 == 0)
        let ended = body.isEnded
        #expect(ended)
    }

    private func recvBody(_ input: String, used expectedUsed: Int) throws -> Reply<ReplyState.RecvBody> {
        var reply = Reply()
        let (used, request) = try reply.tryRequest(b(input))
        #expect(used == expectedUsed)
        #expect(request != nil)
        guard case .recvBody(let r)? = reply.proceed() else { throw HTTP1Error.httpParseFail("Expected RecvBody state") }
        return r
    }

    @Test func postWithContentLength() throws {
        var reply = try recvBody("POST /data HTTP/1.1\r\nhost: test.local\r\ncontent-length: 11\r\n\r\n", used: 61)
        var buf: [UInt8] = []
        let (i, o) = try reply.read(b("Hello World"), into: &buf, maxBytes: 1024)
        #expect(i == 11)
        #expect(o == 11)
        #expect(str(buf) == "Hello World")
        let ended = reply.isEnded
        #expect(ended)
    }

    @Test func headResponseWithRepresentationLength() throws {
        var reply = Reply()
        let (used, request) = try reply.tryRequest(b("HEAD /status HTTP/1.1\r\nhost: test.local\r\n\r\n"))
        #expect(used == 43)
        #expect(request?.method.rawValue == "HEAD")
        #expect(request?.uri.path == "/status")
        guard case .provideResponse(let provide)? = reply.proceed() else {
            Issue.record("Expected ProvideResponse state")
            return
        }
        _ = try provide.provide(response(200, [("content-length", "1000")]))
    }

    @Test func headResponseWithBodyAndFootgun() throws {
        var reply = Reply()
        _ = try reply.tryRequest(b("HEAD /status HTTP/1.1\r\nhost: test.local\r\n\r\n"))
        guard case .provideResponse(var provide)? = reply.proceed() else {
            Issue.record("Expected ProvideResponse state")
            return
        }
        provide.forceSendBody()
        var send = try provide.provide(response(200, [("content-length", "1000")]))
        var output: [UInt8] = []
        _ = try send.write(into: &output, maxBytes: 1024)
        // For HEAD requests, we send headers but no body.
        let s = str(output)
        #expect(s.contains("content-length: 1000"))
        #expect(!s.contains("transfer-encoding"))
    }

    @Test func postStreaming() throws {
        var reply = try recvBody("POST /upload HTTP/1.1\r\nhost: test.local\r\ntransfer-encoding: chunked\r\n\r\n", used: 71)
        var buf: [UInt8] = []
        let (i1, o1) = try reply.read(b("5\r\nhello\r\n"), into: &buf, maxBytes: 1024)
        #expect(i1 == 10)
        #expect(o1 == 5)
        #expect(str(buf) == "hello")
        let (i2, o2) = try reply.read(b("0\r\n\r\n"), into: &buf, maxBytes: 1024 - 5)
        #expect(i2 == 5)
        #expect(o2 == 0)
        let ended = reply.isEnded
        #expect(ended)
    }

    @Test func postSmallInput() throws {
        var reply = Reply()
        for partial in [
            "POST /upload",
            "POST /upload HTTP/1.1\r\n",
            "POST /upload HTTP/1.1\r\nhost: test.local\r\n",
        ] {
            let (used, request) = try reply.tryRequest(b(partial))
            #expect(used == 0)
            #expect(request == nil)
        }
        let (used, request) = try reply.tryRequest(b("POST /upload HTTP/1.1\r\nhost: test.local\r\n\r\n"))
        #expect(used == 43)
        #expect(request?.method.rawValue == "POST")
        #expect(request?.uri.path == "/upload")
    }

    @Test func postWithShortContentLength() throws {
        var reply = try recvBody("POST /upload HTTP/1.1\r\nhost: test.local\r\ncontent-length: 2\r\n\r\n", used: 62)
        var buf: [UInt8] = []
        let (i, o) = try reply.read(b("hello"), into: &buf, maxBytes: 1024)
        #expect(i == 2)
        #expect(o == 2)
        let ended = reply.isEnded
        #expect(ended)
    }

    @Test func postStreamingTooMuch() throws {
        var reply = try recvBody("POST /upload HTTP/1.1\r\nhost: test.local\r\ncontent-length: 5\r\n\r\n", used: 62)
        var buf: [UInt8] = []
        let (i, o) = try reply.read(b("hello world"), into: &buf, maxBytes: 1024)
        #expect(i == 5)
        #expect(o == 5)
    }

    @Test func postStreamingAfterEnd() throws {
        var reply = try recvBody("POST /upload HTTP/1.1\r\nhost: test.local\r\ntransfer-encoding: chunked\r\n\r\n", used: 71)
        var buf: [UInt8] = []
        let (i1, o1) = try reply.read(b("5\r\nhello\r\n"), into: &buf, maxBytes: 1024)
        #expect(i1 == 10 && o1 == 5)
        let (i2, o2) = try reply.read(b("0\r\n\r\n"), into: &buf, maxBytes: 1024 - 5)
        #expect(i2 == 5 && o2 == 0)
        let ended = reply.isEnded
        #expect(ended)
        let (i3, o3) = try reply.read(b("more data"), into: &buf, maxBytes: 1024)
        #expect(i3 == 0 && o3 == 0)
    }

    @Test func postWithShortBodyInput() throws {
        var reply = try recvBody("POST /upload HTTP/1.1\r\nhost: test.local\r\ncontent-length: 11\r\n\r\n", used: 63)
        var buf: [UInt8] = []
        var r = try reply.read(b("He"), into: &buf, maxBytes: 1024)
        #expect(r == (2, 2))
        #expect(str(buf) == "He")
        r = try reply.read(b("llo "), into: &buf, maxBytes: 1024 - 2)
        #expect(r == (4, 4))
        #expect(str(buf) == "Hello ")
        r = try reply.read(b("World"), into: &buf, maxBytes: 1024 - 6)
        #expect(r == (5, 5))
        #expect(str(buf) == "Hello World")
        let ended = reply.isEnded
        #expect(ended)
    }

    @Test func nonStandardMethodIsOk() {
        var reply = Reply()
        #expect(error { () throws(HTTP1Error) in try reply.tryRequest(b("FNORD /page HTTP/1.1\r\nhost: test.local\r\n\r\n")) } == nil)
    }

    @Test func connect() throws {
        var reply = Reply()
        let (used, request) = try reply.tryRequest(b("CONNECT example.com HTTP/1.1\r\nhost: example.com\r\n\r\n"))
        #expect(used == 51)
        #expect(request?.method.rawValue == "CONNECT")
        #expect(request?.uri.path == "")
        // content-length/transfer-encoding is ignored with CONNECT.
        guard case .provideResponse(let provide)? = reply.proceed() else {
            Issue.record("Expected ProvideResponse state")
            return
        }
        var send = try provide.provide(response(200))
        var output: [UInt8] = []
        _ = try send.write(into: &output, maxBytes: 1024)
        #expect(str(output) == "HTTP/1.1 200 OK\r\n\r\n")
        guard case .cleanup = send.proceed() else {
            Issue.record("Expected Cleanup state")
            return
        }
    }

    @Test func connectReadBody() throws {
        var reply = Reply()
        reply.forceRecvBody()
        let (used, request) = try reply.tryRequest(
            b("CONNECT example.com HTTP/1.1\r\nhost: example.com\r\ncontent-length: 1024\r\n\r\n"))
        #expect(used == 73)
        #expect(request?.method.rawValue == "CONNECT")
        #expect(request?.uri.path == "")
        guard case .recvBody? = reply.proceed() else {
            Issue.record("Expected RecvBody state")
            return
        }
    }

    private func connectProvide() throws -> Reply<ReplyState.ProvideResponse> {
        var reply = Reply()
        let (used, request) = try reply.tryRequest(
            b("CONNECT example.com HTTP/1.1\r\nhost: example.com\r\ncontent-length: 1024\r\n\r\n"))
        #expect(used == 73)
        #expect(request?.method.rawValue == "CONNECT")
        guard case .provideResponse(let r)? = reply.proceed() else {
            throw HTTP1Error.httpParseFail("Expected ProvideResponse state")
        }
        return r
    }

    @Test func connectSendBodyFails() throws {
        let provide = try connectProvide()
        var err: HTTP1Error?
        do { _ = try provide.provide(response(200, [("content-length", "1024")])) } catch { err = error }
        #expect(err != nil, "no body allowed on CONNECT response")
    }

    @Test func connectSendBodyWithFootgun() throws {
        var provide = try connectProvide()
        provide.forceSendBody()
        var send = try provide.provide(response(200, [("content-length", "1024")]))
        var output: [UInt8] = []
        _ = try send.write(into: &output, maxBytes: 1024)
        #expect(str(output) == "HTTP/1.1 200 OK\r\ncontent-length: 1024\r\n\r\n")
        guard case .sendBody = send.proceed() else {
            Issue.record("Expected SendBody state")
            return
        }
    }
}
