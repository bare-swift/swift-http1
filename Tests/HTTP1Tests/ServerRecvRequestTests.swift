// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

import HTTP
import Testing

@testable import HTTP1

/// Port of `server/test/state_recv_request.rs`.
@Suite struct ServerRecvRequestTests {
    @Test func parseRequest() throws {
        var reply = Reply()
        let (used, request) = try reply.tryRequest(b("GET /path HTTP/1.1\r\nhost: example.com\r\n\r\n"))
        #expect(used == 41)
        let r = try #require(request)
        #expect(r.uri.path == "/path")
        #expect(r.method == "GET")
        #expect(r.headers.values(for: .host).first == "example.com")
    }

    @Test func incompleteRequest() throws {
        var reply = Reply()
        let (used, request) = try reply.tryRequest(b("GET /path HTTP/1.1\r\nhost: example.com\r\n"))
        #expect(used == 0)
        #expect(request == nil)
    }

    @Test func malformedRequest() {
        var reply = Reply()
        #expect(error { () throws(HTTP1Error) in try reply.tryRequest(b("GET /path INVALID/1.1\r\nhost: example.com\r\n\r\n")) } != nil)
    }

    private func proceed(_ input: String) throws -> RecvRequestResult? {
        var reply = Reply()
        let (_, request) = try reply.tryRequest(b(input))
        #expect(request != nil)
        return reply.proceed()
    }

    @Test func proceedToSend100() throws {
        let r = try proceed("POST /path HTTP/1.1\r\nhost: example.com\r\ncontent-length: 5\r\nexpect: 100-continue\r\n\r\n")
        guard case .send100? = consume r else { Issue.record("Expected Send100 state"); return }
    }

    @Test func proceedToRecvBody() throws {
        let r = try proceed("POST /path HTTP/1.1\r\nhost: example.com\r\ncontent-length: 5\r\n\r\n")
        guard case .recvBody? = consume r else { Issue.record("Expected RecvBody state"); return }
    }

    @Test func proceedToProvideResponse() throws {
        let r = try proceed("GET /path HTTP/1.1\r\nhost: example.com\r\n\r\n")
        guard case .provideResponse? = consume r else { Issue.record("Expected ProvideResponse state"); return }
    }

    @Test func cannotProceedWithoutRequest() {
        let reply = Reply()
        let canProceed = reply.canProceed
        #expect(!canProceed)
        let proceeded = isNil(reply.proceed())
        #expect(proceeded)
    }

    @Test func proceedToProvideResponseWithZeroLength() throws {
        let r = try proceed("POST /path HTTP/1.1\r\nhost: example.com\r\ncontent-length: 0\r\n\r\n")
        guard case .provideResponse? = consume r else { Issue.record("Expected ProvideResponse state"); return }
    }

    @Test func proceedToRecvBodyWithGet() throws {
        let r = try proceed("GET /path HTTP/1.1\r\nhost: example.com\r\ncontent-length: 5\r\n\r\n")
        guard case .recvBody? = consume r else { Issue.record("Expected RecvBody state"); return }
    }

    @Test func proceedToProvideResponseWithHead() throws {
        let r = try proceed("HEAD /path HTTP/1.1\r\nhost: example.com\r\ncontent-length: 5\r\n\r\n")
        guard case .provideResponse? = consume r else { Issue.record("Expected ProvideResponse state"); return }
    }

    @Test func proceedToProvideResponseWithHeadExpect() throws {
        let r = try proceed("HEAD /path HTTP/1.1\r\nhost: example.com\r\nexpect: 100-continue\r\n\r\n")
        guard case .provideResponse? = consume r else { Issue.record("Expected ProvideResponse state"); return }
    }

    @Test func proceedToSend100WithGetChunked() throws {
        let r = try proceed(
            "GET /path HTTP/1.1\r\nhost: example.com\r\ntransfer-encoding: chunked\r\nexpect: 100-continue\r\n\r\n")
        guard case .send100? = consume r else { Issue.record("Expected Send100 state"); return }
    }

    @Test func duplicateIdenticalContentLengthIsAccepted() throws {
        var reply = Reply()
        let input = "POST /path HTTP/1.1\r\nhost: example.com\r\ncontent-length: 42\r\ncontent-length: 042\r\n\r\n"
        let (used, request) = try reply.tryRequest(b(input))
        #expect(used == input.utf8.count)
        #expect(request != nil)
    }

    private func requestError(_ input: String) -> HTTP1Error? {
        var reply = Reply()
        return error { () throws(HTTP1Error) in try reply.tryRequest(b(input)) }
    }

    @Test func duplicateDifferingContentLengthIsRejected() {
        #expect(
            requestError("POST /path HTTP/1.1\r\nhost: example.com\r\ncontent-length: 42\r\ncontent-length: 43\r\n\r\n")
                == .tooManyContentLengthHeaders)
    }

    @Test func contentLengthWithSignIsRejected() {
        #expect(requestError("POST /path HTTP/1.1\r\nhost: example.com\r\ncontent-length: +42\r\n\r\n") == .badContentLengthHeader)
    }

    @Test func contentLengthListWithDifferingValuesIsRejected() {
        #expect(
            requestError("POST /path HTTP/1.1\r\nhost: example.com\r\ncontent-length: 42, 43\r\n\r\n")
                == .tooManyContentLengthHeaders)
    }

    @Test func emptyContentLengthIsRejected() {
        #expect(requestError("POST /path HTTP/1.1\r\nhost: example.com\r\ncontent-length:\r\n\r\n") == .badContentLengthHeader)
    }

    @Test func unframedRequestsHaveNoBody() throws {
        for method in ["POST", "PUT", "PATCH"] {
            for version in ["HTTP/1.0", "HTTP/1.1"] {
                var reply = Reply()
                let head = "\(method) / \(version)\r\nhost: example.com\r\n\r\n"
                let input = head + "GET /next HTTP/1.1\r\nhost: example.com\r\n\r\n"
                let (used, request) = try reply.tryRequest(b(input))
                #expect(used == head.utf8.count)
                #expect(request != nil)
                guard case .provideResponse? = reply.proceed() else {
                    Issue.record("\(method) \(version)")
                    continue
                }
            }
        }
    }

    @Test func unframedRequestWithExpectSkips100Continue() throws {
        // There is no body to continue, so no 100 Continue is owed.
        let r = try proceed("POST / HTTP/1.1\r\nhost: example.com\r\nexpect: 100-continue\r\n\r\n")
        guard case .provideResponse? = consume r else { Issue.record("Expected ProvideResponse"); return }
    }

    @Test func requestWithNonChunkedTransferEncodingIsRejected() {
        #expect(
            requestError(
                "POST / HTTP/1.1\r\nhost: example.com\r\ntransfer-encoding: gzip\r\n\r\nGET /next HTTP/1.1\r\nhost: example.com\r\n\r\n"
            ) != nil)
    }

    @Test func requestWithTransferEncodingAndContentLengthIsRejected() {
        for headers in [
            "transfer-encoding: chunked\r\ncontent-length: 5\r\n",
            "content-length: 5\r\ntransfer-encoding: chunked\r\n",
            "transfer-encoding: chunked\r\ncontent-length: 0\r\n",
        ] {
            #expect(
                requestError("POST / HTTP/1.1\r\nhost: example.com\r\n\(headers)\r\n") == .conflictingBodyHeaders,
                "\(headers)")
        }
    }

    @Test func headAndConnectRejectConflictingBodyHeaders() {
        for method in ["HEAD", "CONNECT"] {
            #expect(
                requestError(
                    "\(method) / HTTP/1.1\r\nhost: example.com\r\ntransfer-encoding: chunked\r\ncontent-length: 5\r\n\r\n")
                    == .conflictingBodyHeaders, "\(method)")
        }
    }

    private func requestError(_ method: String, _ version: String, _ headers: String) -> HTTP1Error? {
        requestError("\(method) / \(version)\r\nhost: example.com\r\n\(headers)\r\n")
    }

    @Test func strictRequestTransferEncoding() {
        for headers in [
            "transfer-encoding: gzip\r\n",
            "transfer-encoding: chunked, gzip\r\n",
            "transfer-encoding: chunked\r\ntransfer-encoding: gzip\r\n",
            "transfer-encoding: chunked, chunked\r\n",
            "transfer-encoding: chunked;foo=bar\r\n",
            "transfer-encoding: \r\n",
            "transfer-encoding: ,\r\n",
            "transfer-encoding: \"chunked\"\r\n",
        ] {
            for method in ["POST", "HEAD"] {
                #expect(requestError(method, "HTTP/1.1", headers) == .badTransferEncodingHeader, "\(method) \(headers)")
            }
        }
    }

    @Test func unsupportedRequestTransferCoding() {
        for headers in [
            "transfer-encoding: gzip\r\ntransfer-encoding: chunked\r\n",
            "transfer-encoding: gzip, ChUnKeD\r\n",
            "transfer-encoding: custom; key=\"a,b\", chunked\r\n",
        ] {
            for method in ["POST", "HEAD"] {
                #expect(requestError(method, "HTTP/1.1", headers) == .unsupportedTransferCoding, "\(method) \(headers)")
            }
        }
    }

    @Test func unsupportedCodingWithQuotedComma() {
        let headers = "transfer-encoding: custom; key=\"a, chunked\", chunked\r\n"
        #expect(requestError("POST", "HTTP/1.1", headers) == .unsupportedTransferCoding)
    }

    @Test func malformedUnsupportedCodingIsBadHeader() {
        for coding in ["gzip@", "gzip;", "gzip; key", "gzip; key=", "gzip garbage"] {
            #expect(
                requestError("POST", "HTTP/1.1", "transfer-encoding: \(coding), chunked\r\n") == .badTransferEncodingHeader,
                "\(coding)")
        }
    }

    @Test func http10RequestTransferEncodingIsRejected() {
        for headers in [
            "transfer-encoding: chunked\r\n",
            "transfer-encoding: chunked\r\nconnection: keep-alive\r\n",
            "transfer-encoding: chunked\r\ncontent-length: 5\r\n",
        ] {
            #expect(requestError("POST", "HTTP/1.0", headers) == .transferEncodingInHTTP10, "\(headers)")
        }
    }

    @Test func chunkedRequestTransferEncoding() throws {
        for headers in [
            "transfer-encoding: chunked\r\n",
            "transfer-encoding: ChUnKeD\r\n",
            "transfer-encoding: chunked,\r\n",
            "transfer-encoding: , chunked\r\n",
            "transfer-encoding: \r\ntransfer-encoding: chunked\r\n",
            "transfer-encoding: chunked ,  , \r\n",
        ] {
            var reply = Reply()
            _ = try reply.tryRequest(b("POST / HTTP/1.1\r\nhost: example.com\r\n\(headers)\r\n"))
            guard case .recvBody(let r)? = reply.proceed() else {
                Issue.record("\(headers)")
                continue
            }
            #expect(r.bodyMode == .chunked, "\(headers)")
        }
    }

    @Test func transferEncodingAndContentLengthConflictEvenForInvalidCodings() {
        for coding in ["gzip", "gzip, chunked", "chunked, gzip", ""] {
            #expect(
                requestError("POST", "HTTP/1.1", "transfer-encoding: \(coding)\r\ncontent-length: 5\r\n")
                    == .conflictingBodyHeaders, "\(coding)")
        }
    }

    @Test func http10RejectsEveryTransferEncoding() {
        for coding in ["gzip", "gzip, chunked", "chunked, gzip", ""] {
            #expect(requestError("POST", "HTTP/1.0", "transfer-encoding: \(coding)\r\n") == .transferEncodingInHTTP10, "\(coding)")
        }
    }
}
