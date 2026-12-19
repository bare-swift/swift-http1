// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

import HTTP
import Testing

@testable import HTTP1

/// Port of the unit tests in `body.rs`.
@Suite struct BodyTests {
    private func cl(_ values: [String]) -> Result<UInt64?, HTTP1Error> {
        let headers = values.map { try! HeaderValue(bytes: Array($0.utf8)) }
        do {
            return .success(try parseContentLength(headers))
        } catch {
            return .failure(error)
        }
    }

    @Test func contentLengthSingleValues() {
        #expect(cl([]) == .success(nil))
        #expect(cl(["0"]) == .success(0))
        #expect(cl(["42"]) == .success(42))
        #expect(cl(["042"]) == .success(42))
        #expect(cl([" 42 "]) == .success(42))
        #expect(cl(["18446744073709551615"]) == .success(UInt64.max))
    }

    @Test func contentLengthRepeatsMustAgree() {
        #expect(cl(["42", "42"]) == .success(42))
        #expect(cl(["42, 42"]) == .success(42))
        #expect(cl(["42", "042"]) == .success(42))
        #expect(cl(["42,42", "42"]) == .success(42))
        #expect(cl(["42", "43"]) == .failure(.tooManyContentLengthHeaders))
        #expect(cl(["42, 43"]) == .failure(.tooManyContentLengthHeaders))
        #expect(cl(["43", "42, 42"]) == .failure(.tooManyContentLengthHeaders))
    }

    @Test func contentLengthMustBeDigits() {
        for v in [["+42"], ["-1"], ["4 2"], ["42abc"], ["0x2a"], [""], ["  "], ["42,"], ["42,,42"], ["42", ""],
            ["18446744073709551616"], ["99999999999999999999999"]]
        {
            #expect(cl(v) == .failure(.badContentLengthHeader), "\(v)")
        }
    }

    @Test func calculateMaxInputValues() {
        let cases: [(Int, Int)] = [
            (0, 0), (1, 0), (2, 0), (9, 1), (10, 2), (11, 3), (10247, 10239), (10248, 10240), (10249, 10240),
            (10250, 10240), (10257, 10241), (10258, 10242), (10259, 10243),
        ]
        for (input, expected) in cases {
            #expect(calculateMaxInput(input) == expected, "\(input)")
        }
    }

    @Test func chunkedFinishRequiresBufferCapacity() {
        var writer = BodyWriter.chunked()
        // Output limit too small for "0\r\n\r\n" (5 bytes): must not mark ended.
        for len in 0..<5 {
            var out: [UInt8] = []
            let used = withWriter(&out, maxBytes: len) { w in writer.write([], &w) }
            #expect(used == 0)
            #expect(out.isEmpty)
            #expect(!writer.isEnded)
        }
        // An exact 5-byte limit succeeds and marks ended.
        var out: [UInt8] = []
        let used = withWriter(&out, maxBytes: 5) { w in writer.write([], &w) }
        #expect(used == 0)
        #expect(str(out) == "0\r\n\r\n")
        #expect(writer.isEnded)
        // Subsequent empty writes do not emit a duplicate terminator.
        var extra: [UInt8] = []
        _ = withWriter(&extra, maxBytes: 5) { w in writer.write([], &w) }
        #expect(extra.isEmpty)
    }

    private func transferEncoding(_ values: [String]) -> HeaderMap<HeaderValue> {
        var headers = HeaderMap<HeaderValue>()
        for v in values { _ = headers.append(try! HeaderValue(v), for: .transferEncoding) }
        return headers
    }

    /// Responses we receive are decoded leniently: any list naming chunked is read as chunked.
    @Test func responseReaderDetectsChunkedInListsAndRepeatedHeaders() throws {
        for values in [["gzip, chunked"], ["chunked, gzip"], ["gzip", " ChUnKeD "]] {
            let r = try BodyReader.forResponse(
                http10: false, method: .get, statusCode: 200, forceRecv: false, headers: transferEncoding(values))
            #expect(r.bodyMode == .chunked, "\(values)")
        }
    }

    /// Requests we receive are framed strictly (RFC 9112 section 6.1).
    @Test func requestReaderRejectsCodingsOtherThanChunked() {
        for (values, err) in [
            (["gzip, chunked"], HTTP1Error.unsupportedTransferCoding),
            (["chunked, gzip"], .badTransferEncodingHeader),
            (["gzip", " ChUnKeD "], .unsupportedTransferCoding),
        ] {
            let got = error { () throws(HTTP1Error) in
                try BodyReader.forRequest(http10: false, method: .post, forceRecv: false, headers: transferEncoding(values))
            }
            #expect(got == err, "\(values)")
        }
    }
}

/// Port of the unit tests in `chunk.rs`.
@Suite struct DechunkerTests {
    private func parse(_ d: inout Dechunker, _ input: String, _ out: inout [UInt8]) throws -> (Int, Int) {
        try d.parseInput(b(input), into: &out, maxOut: 1024 - out.count)
    }

    @Test func dechunkSize() throws {
        var d = Dechunker.size
        var out: [UInt8] = []
        #expect(try parse(&d, "", &out) == (0, 0))
        #expect(try parse(&d, "2", &out) == (0, 0))
        #expect(try parse(&d, "2\r", &out) == (0, 0))
        #expect(d.left == 0)
        #expect(try parse(&d, "2\r\n", &out) == (3, 0))
        #expect(d.left == 2)
    }

    @Test func dechunkSizeMeta() throws {
        var d = Dechunker.size
        var out: [UInt8] = []
        #expect(try parse(&d, "2;meta\r", &out) == (0, 0))
        #expect(try parse(&d, "2;meta\r\n", &out) == (8, 0))
    }

    @Test func dechunkSizeNotMeta() throws {
        var d = Dechunker.size
        var out: [UInt8] = []
        #expect(try parse(&d, "9\r\nnot meta;\r\n", &out) == (14, 9))
        #expect(str(out) == "not meta;")
    }

    @Test func dechunkData() throws {
        var d = Dechunker.size
        var out: [UInt8] = []
        #expect(try parse(&d, "2\r\nOK", &out) == (5, 2))
        #expect(str(out) == "OK")
        #expect(d.left == 0)
        #expect(try parse(&d, "\r\n", &out) == (2, 0))
        #expect(d.left == 0)
        #expect(!d.isEnded)
        #expect(!d.isEnding)
        #expect(try parse(&d, "0\r\n", &out) == (3, 0))
        #expect(!d.isEnded)
        #expect(d.isEnding)
        #expect(try parse(&d, "\r\n", &out) == (2, 0))
        #expect(d.isEnded)
        #expect(!d.isEnding)
    }

    @Test func dechunkOneChunkAtATime() throws {
        var d = Dechunker.size
        var out: [UInt8] = []
        #expect(try parse(&d, "4\r\ndata\r\n4\r\nmoar\r\n", &out) == (9, 4))
        // Stop reading on every chunk boundary.
        #expect(d.isOnChunkBoundary)
        #expect(str(out) == "data")
    }
}

/// Port of the unit tests in `parser.rs`.
@Suite struct ParserTests {
    @Test func ensureNoHalfResponse() {
        let bytes = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 100\r\n\r\n"
        #expect(error { () throws(HTTP1Error) in try HTTP1Parser.tryParseResponse(b(bytes), maxHeaders: 0) } != nil)
    }

    @Test func errorOnInvalidAuthority() {
        #expect(error { () throws(HTTP1Error) in try HTTP1Parser.tryParseRequest(b("GET example\".com HTTP/1.1\r\n\r\n"), maxHeaders: 0) } != nil)
    }

    // httparse accepts any three ASCII digits as a status code, but StatusCode
    // only allows 100...999. Codes below 100 must surface as an error.
    @Test func errorOnInvalidStatusCode() {
        for s in ["HTTP/1.1 000 NOK\r\n\r\n", "HTTP/1.1 099 NOK\r\n\r\n"] {
            let err = error { () throws(HTTP1Error) in try HTTP1Parser.tryParseResponse(b(s), maxHeaders: 20) }
            #expect(err == .httpParseFail("invalid status code: \(s.dropFirst(9).prefix(3))"))
        }
    }

    @Test func errorOnInvalidStatusCodePartial() {
        #expect(error { () throws(HTTP1Error) in try HTTP1Parser.tryParsePartialResponse(b("HTTP/1.1 000 NOK\r\n"), maxHeaders: 20) } != nil)
    }

    private func responseWithHeaderNameLen(_ len: Int) -> String {
        "HTTP/1.1 200 OK\r\n\(String(repeating: "a", count: len)): x\r\n\r\n"
    }

    @Test func errorOnTooLongHeaderName() {
        #expect(error { () throws(HTTP1Error) in try HTTP1Parser.tryParseResponse(b(responseWithHeaderNameLen(65_535)), maxHeaders: 20) } == nil)
        #expect(error { () throws(HTTP1Error) in try HTTP1Parser.tryParseResponse(b(responseWithHeaderNameLen(65_536)), maxHeaders: 20) } != nil)
    }

    @Test func errorOnTooLongHeaderNamePartial() {
        #expect(error { () throws(HTTP1Error) in try HTTP1Parser.tryParsePartialResponse(b(responseWithHeaderNameLen(65_535)), maxHeaders: 20) } == nil)
        #expect(error { () throws(HTTP1Error) in try HTTP1Parser.tryParsePartialResponse(b(responseWithHeaderNameLen(65_536)), maxHeaders: 20) } != nil)
    }

    @Test func partialResponseKeepsHeadersAfterEmptyValue() throws {
        // An empty header value is legal and must not end the parsed headers.
        let bytes = "HTTP/1.1 302 Found\r\nX-Empty:\r\nLocation: http://example.com/\r\n"
        let res = try #require(try HTTP1Parser.tryParsePartialResponse(b(bytes), maxHeaders: 20))
        #expect(res.status.code == 302)
        #expect(res.headers.values(for: "x-empty").first == "")
        #expect(res.headers.values(for: "location").first == "http://example.com/")
    }

    @Test func boundaryStatusCodesParse() throws {
        let r100 = try #require(try HTTP1Parser.tryParseResponse(b("HTTP/1.1 100 Continue\r\n\r\n"), maxHeaders: 20))
        #expect(r100.head.status.code == 100)
        let r999 = try #require(try HTTP1Parser.tryParseResponse(b("HTTP/1.1 999 Whatever\r\n\r\n"), maxHeaders: 20))
        #expect(r999.head.status.code == 999)
    }
}

/// Port of the unit tests in `ext.rs`.
@Suite struct HeaderTokenTests {
    private func headers(_ lines: [(String, String)]) -> HeaderMap<HeaderValue> {
        var map = HeaderMap<HeaderValue>()
        for (k, v) in lines { _ = map.append(try! HeaderValue(v), for: try! HeaderName(k)) }
        return map
    }

    // Connection options are comma-separated tokens compared case-insensitively (RFC 9110 §7.6.1).
    @Test func hasIsCaseInsensitive() {
        #expect(headers([("connection", "Close")]).has(.connection, "close"))
        #expect(headers([("connection", "Keep-Alive")]).has(.connection, "keep-alive"))
    }

    @Test func hasFindsElementInList() {
        var h = headers([("connection", "keep-alive, close")])
        #expect(h.has(.connection, "close"))
        #expect(h.has(.connection, "keep-alive"))
        h = headers([("connection", "close,Upgrade")])
        #expect(h.has(.connection, "close"))
        #expect(h.has(.connection, "upgrade"))
    }

    @Test func hasAcrossRepeatedLines() {
        #expect(headers([("connection", "keep-alive"), ("connection", "close")]).has(.connection, "close"))
    }

    @Test func hasNoPartialOrWrongHeaderMatch() {
        #expect(!headers([("connection", "closed")]).has(.connection, "close"))
        #expect(!headers([("connection", "keep-alive")]).has(.connection, "close"))
        #expect(!headers([("upgrade", "close")]).has(.connection, "close"))
        #expect(!headers([("connection", "")]).has(.connection, "close"))
    }

    @Test func hasExpect100IsCaseInsensitive() {
        // RFC 9110 §10.1.1
        #expect(headers([("expect", "100-Continue")]).hasExpect100())
        #expect(headers([("expect", "100-continue")]).hasExpect100())
    }
}

/// Port of `server/amended.rs`'s `transfer_encoding_tests`.
@Suite struct AmendedResponseTests {
    @Test func responseWriterDetectsChunkedInListsAndRepeatedHeaders() throws {
        for values in [["gzip, chunked"], ["chunked, gzip"], ["gzip", "ChUnKeD"]] {
            let res = AmendedResponse(response(200, values.map { ("transfer-encoding", $0) }))
            #expect(try res.analyze(.none()).bodyMode.isChunked)
        }
    }

    @Test func responseRejectsContentLengthWithListedChunked() {
        for value in ["gzip, chunked", "chunked, gzip"] {
            let res = AmendedResponse(response(200, [("transfer-encoding", value), ("content-length", "5")]))
            #expect(error { () throws(HTTP1Error) in try res.analyze(.none()) } == .conflictingBodyHeaders)
        }
    }
}

/// Port of `util.rs`'s `ArrayVec` tests, for ``CloseReasons``, the type that
/// replaces it here. Only the behavior the state machine relies on applies.
@Suite struct CloseReasonsTests {
    @Test func recordKeepsOrderAndSkipsDuplicates() {
        var r = CloseReasons()
        #expect(r.isEmpty)
        r.record(.clientConnectionClose)
        r.record(.clientConnectionClose)
        r.record(.closeDelimitedBody)
        #expect(r.reasons == [.clientConnectionClose, .closeDelimitedBody])
        #expect(r.first == .clientConnectionClose)
    }

    @Test func recordChecksCapacity() {
        var r = CloseReasons()
        for reason in [CloseReason.clientConnectionClose, .serverConnectionClose, .closeDelimitedBody, .unreadRequestBody, .protocolSwitch] {
            r.record(reason)
        }
        #expect(r.reasons.count == 4)
        #expect(!r.reasons.contains(.protocolSwitch))
    }
}
