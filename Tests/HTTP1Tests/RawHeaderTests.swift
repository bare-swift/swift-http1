// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

import HTTP
import Testing

@testable import HTTP1

/// A request head plus its header casing: the crate's `Request` with `header_raw` extensions.
private struct RawRequest {
    var head: RequestHead
    var casing = HeaderCasing()

    init(_ method: String, _ uri: String) { head = request(method, uri) }

    func raw(_ name: String, _ value: [UInt8]) throws(HTTP1Error) -> RawRequest {
        var r = self
        try r.head.appendRaw(name, value, casing: &r.casing)
        return r
    }

    func raw(_ name: String, _ value: String) -> RawRequest { try! raw(name, Array(value.utf8)) }

    func typed(_ name: String, _ value: String) -> RawRequest {
        var r = self
        _ = r.head.headers.append(try! HeaderValue(value), for: try! HeaderName(name))
        return r
    }

    func call() -> Call<CallState.Prepare> { Call(request: head, headerCasing: casing) }
}

/// Writes the whole head in `size`-byte steps, like the crate's `output` helper.
private func output(_ r: RawRequest, _ size: Int) throws -> [UInt8] {
    var call = r.call().proceed()
    var result: [UInt8] = []
    while !call.canProceed {
        var buffer: [UInt8] = []
        _ = try call.write(into: &buffer, maxBytes: size)
        result += buffer
    }
    return result
}

private func writeError(_ r: RawRequest) -> HTTP1Error? {
    var call = r.call().proceed()
    var out: [UInt8] = []
    return error { () throws(HTTP1Error) in try call.write(into: &out, maxBytes: 256) }
}

/// Port of `client/rawheaders.rs` tests.
@Suite struct RawHeaderTests {
    @Test func typedAndRawHeadersKeepMapOrderIncrementally() throws {
        for raw in [false, true] {
            var r = RawRequest("GET", "http://q.test")
            for (name, value) in [
                ("x-first", "one"), ("x-remove", "gone"), ("x-second", "middle"),
                ("x-first", "two"), ("x-third", "last"), ("x-second", "end"),
            ] {
                r = raw ? r.raw(name, value) : r.typed(name, value)
            }
            _ = r.head.headers.removeValues(for: try HeaderName("x-remove"))
            var expected = Array("GET / HTTP/1.1\r\nhost: q.test\r\n".utf8)
            for (name, value) in r.head.headers {
                expected += Array(name.rawValue.utf8) + Array(": ".utf8) + value.bytes + Array("\r\n".utf8)
            }
            expected += Array("\r\n".utf8)
            #expect(try output(r, 24) == expected, "raw: \(raw)")
        }
    }

    @Test func preservesMixedDuplicatesAndTypedHeadersIncrementally() throws {
        let r = try RawRequest("GET", "http://q.test").typed("X-SECRET", "typed").raw("X-SECRET", "one")
            .raw("x-SeCrEt", [0xFF]).typed("X-SECRET", "last")
        let expected =
            Array("GET / HTTP/1.1\r\nhost: q.test\r\nx-secret: typed\r\nX-SECRET: one\r\nx-SeCrEt: ".utf8) + [0xFF]
            + Array("\r\nx-secret: last\r\n\r\n".utf8)
        #expect(try output(r, 24) == expected)
    }

    @Test func removeAndReappendUsesLatestExplicitCasing() throws {
        var r = RawRequest("GET", "http://q.test").raw("X-SECRET", "old")
        for name in ["x-SeCrEt", "X-secret", "X-SeCrEt"] {
            _ = r.head.headers.removeValues(for: try HeaderName("x-secret"))
            r = r.raw(name, "new")
            #expect(r.casing.entries.count == 1)
            #expect(r.casing.entries[0].index == 0)
            #expect(r.casing.entries[0].casing == name)
        }
        #expect(str(try output(r, 24)) == "GET / HTTP/1.1\r\nhost: q.test\r\nX-SeCrEt: new\r\n\r\n")
    }

    @Test func validatesNamesAndValues() {
        for name in ["", "X Bad", "X:Bad", "X\r\nInjected", "é"] {
            #expect(throws: HTTP1Error.self, "\(name.debugDescription)") {
                try RawRequest("GET", "http://q.test").raw(name, Array("ok".utf8))
            }
        }
        for value in ["bad\r\nInjected: yes", "bad\n", "bad\0"] {
            #expect(throws: HTTP1Error.self, "\(value.debugDescription)") {
                try RawRequest("GET", "http://q.test").raw("X-Good", Array(value.utf8))
            }
        }
        // The crate's third case ("bad uri") is a `Request::builder()` error,
        // not a header_raw one; here a URI is parsed before a head exists.
    }

    @Test func amendmentsDoNotConsumeOriginalOrdinals() throws {
        var call = RawRequest("GET", "http://q.test").raw("X-SECRET", "original").call()
        try call.header("X-SECRET", "amended")
        var send = call.proceed()
        var out: [UInt8] = []
        _ = try send.write(into: &out, maxBytes: 256)
        #expect(str(out) == "GET / HTTP/1.1\r\nx-secret: amended\r\nhost: q.test\r\nX-SECRET: original\r\n\r\n")
    }

    @Test func rawHeadersStillParticipateInProtocolValidation() {
        #expect(writeError(RawRequest("GET", "http://q.test").raw("HOST", "q.test").typed("host", "other.test")) == .tooManyHostHeaders)
        #expect(
            writeError(RawRequest("POST", "http://q.test").raw("Content-Length", "1").typed("content-length", "2"))
                == .tooManyContentLengthHeaders)
        #expect(writeError(RawRequest("POST", "http://q.test").raw("CONTENT-LENGTH", "1, 2")) == .badContentLengthHeader)
        var http2 = RawRequest("GET", "http://q.test").raw("X-SECRET", "ok")
        http2.head.version = .http2
        #expect(writeError(http2) == .unsupportedVersion)
    }

    @Test func redirectRemovesSensitiveValuesAndKeepsRemainingCasing() throws {
        var r = RawRequest("GET", "http://q.test")
        for (name, value) in [("AUTHORIZATION", "secret"), ("COOKIE", "secret"), ("CONTENT-LENGTH", "0"), ("X-SECRET", "kept")] {
            r = r.raw(name, value)
        }
        let call = r.call()
        var redirect = Call<CallState.Redirect>(call.inner)
        redirect.inner.status = .found
        redirect.inner.location = HeaderValue(static: "http://other.test/")
        guard let prepare = try redirect.asNewCall(.never) else {
            Issue.record("expected a new call")
            return
        }
        var next = prepare.proceed()
        var out: [UInt8] = []
        _ = try next.write(into: &out, maxBytes: 256)
        #expect(str(out) == "GET / HTTP/1.1\r\nhost: other.test\r\nX-SECRET: kept\r\n\r\n")
    }

    @Test func removedMetadataDoesNotAffectRegeneratedHeaders() throws {
        var r = RawRequest("GET", "http://q.test").raw("HOST", "old.test")
        _ = r.head.headers.removeValues(for: .host)
        #expect(str(try output(r, 24)) == "GET / HTTP/1.1\r\nhost: q.test\r\n\r\n")
    }
}

/// Port of the `client/amended.rs` tests.
@Suite struct AmendedRequestTests {
    private func join(_ base: String, _ location: String) throws -> String {
        try joinLocation(try URI(base), location).description
    }

    @Test func joinAbsoluteURI() throws {
        #expect(try join("https://example.com/a/b", "http://other.example.com/c") == "http://other.example.com/c")
    }

    @Test func joinRootRelativePath() throws {
        #expect(try join("https://example.com/a/b", "/c") == "https://example.com/c")
    }

    @Test func joinRelativePath() throws {
        #expect(try join("https://example.com/a/b", "c/d") == "https://example.com/a/c/d")
    }

    @Test func joinNetworkPathReference() throws {
        #expect(
            try join("https://www.wikidata.org/wiki/Special:EntityData/Q2", "//www.wikidata.org/wiki/Special:EntityData/Q2.ttl")
                == "https://www.wikidata.org/wiki/Special:EntityData/Q2.ttl")
    }

    @Test func joinNetworkPathReferenceKeepsBaseScheme() throws {
        #expect(try join("http://example.com/a/b", "//other.example.com/c") == "http://other.example.com/c")
    }

    @Test func joinNetworkPathReferenceKeepsAuthorityDetails() throws {
        #expect(try join("https://example.com/x", "//other.example.com:8443/y?q=1") == "https://other.example.com:8443/y?q=1")
    }

    @Test func requestWriterDetectsChunkedInListsAndRepeatedHeaders() throws {
        for values in [["gzip, chunked"], ["chunked, gzip"], ["gzip", "ChUnKeD"]] {
            let head = request("POST", "http://example.test/", values.map { ("transfer-encoding", $0) })
            let info = try AmendedRequest(head, casing: HeaderCasing()).analyze(.none(), allowNonStandardMethods: false)
            #expect(info.bodyMode.isChunked, "\(values)")
        }
    }
}
