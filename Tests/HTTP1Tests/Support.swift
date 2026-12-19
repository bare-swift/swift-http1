// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

import HTTP
import Testing

@testable import HTTP1

/// Bytes of an ASCII string literal, as Rust's `b"..."`.
func b(_ s: String) -> ArraySlice<UInt8> { ArraySlice(s.utf8) }

func str(_ bytes: [UInt8]) -> String { String(decoding: bytes, as: UTF8.self) }

/// The error `body` throws, or `nil`.
func error<R>(_ body: () throws(HTTP1Error) -> R) -> HTTP1Error? {
    do {
        _ = try body()
        return nil
    } catch {
        return error
    }
}

/// Builds a response head the way the crate's tests use `Response::builder()`.
func response(
    _ status: UInt16 = 200,
    version: Version = .http11,
    _ headers: [(String, String)] = []
) -> ResponseHead {
    var map = HeaderMap<HeaderValue>()
    for (k, v) in headers {
        _ = map.append(try! HeaderValue(v), for: try! HeaderName(k))
    }
    return ResponseHead(status: try! StatusCode(status), version: version, headers: map)
}

/// The crate's `server::test::scenario::Scenario`: drives a ``Reply`` to a given state.
struct Scenario {
    var method: String = "GET"
    var path: String = "/"
    var version: Version = .http11
    var headers: [(String, String)] = []
    var requestBody: [UInt8] = []
    var response: ResponseHead = ResponseHead()
    var responseBody: [UInt8] = []

    static func request(_ method: String, _ uri: String) -> Scenario {
        var s = Scenario()
        s.method = method
        let u = try! URI(uri)
        s.path = u.path.isEmpty ? (method == "CONNECT" ? uri : "/") : u.path
        return s
    }

    static func get(_ uri: String) -> Scenario { request("GET", uri) }
    static func head(_ uri: String) -> Scenario { request("HEAD", uri) }
    static func post(_ uri: String) -> Scenario { request("POST", uri) }
    static func put(_ uri: String) -> Scenario { request("PUT", uri) }
    static func options(_ uri: String) -> Scenario { request("OPTIONS", uri) }
    static func delete(_ uri: String) -> Scenario { request("DELETE", uri) }
    static func trace(_ uri: String) -> Scenario { request("TRACE", uri) }
    static func connect(_ uri: String) -> Scenario { request("CONNECT", uri) }
    static func patch(_ uri: String) -> Scenario { request("PATCH", uri) }

    func header(_ key: String, _ value: String) -> Scenario {
        var s = self
        s.headers.append((key, value))
        return s
    }

    func version(_ v: Version) -> Scenario {
        var s = self
        s.version = v
        return s
    }

    func requestBody(_ body: String, chunked: Bool) -> Scenario {
        requestBody(Array(body.utf8), chunked: chunked)
    }

    func requestBody(_ body: [UInt8], chunked: Bool) -> Scenario {
        var s = self
        if chunked {
            s.requestBody = Array("\(String(body.count, radix: 16))\r\n".utf8) + body + Array("\r\n0\r\n\r\n".utf8)
            return s.header("transfer-encoding", "chunked")
        }
        s.requestBody = body
        return s.header("content-length", String(body.count))
    }

    func response(_ r: ResponseHead) -> Scenario {
        var s = self
        s.response = r
        return s
    }

    func responseBody(_ body: String) -> Scenario {
        var s = self
        s.responseBody = Array(body.utf8)
        return s
    }

    var hasExpect100: Bool {
        headers.contains { $0.0.lowercased() == "expect" && $0.1 == "100-continue" }
    }

    func writeRequest() -> [UInt8] {
        var out = "\(method) \(path) \(version)\r\n"
        for (k, v) in headers { out += "\(k.lowercased()): \(v)\r\n" }
        out += "\r\n"
        return Array(out.utf8)
    }

    func toRecvRequest() -> Reply<ReplyState.RecvRequest> { Reply() }

    func toSend100() -> Reply<ReplyState.Send100> {
        var reply = toRecvRequest()
        let (_, request) = try! reply.tryRequest(writeRequest()[...])
        precondition(request != nil)
        guard case .send100(let r) = reply.proceed() else {
            fatalError("Incorrect scenario not leading to toSend100()")
        }
        return r
    }

    func toRecvBody() -> Reply<ReplyState.RecvBody> {
        var reply = toRecvRequest()
        let (_, request) = try! reply.tryRequest(writeRequest()[...])
        precondition(request != nil)
        if hasExpect100 {
            guard case .send100(let r) = reply.proceed() else { fatalError("expected Send100") }
            var out: [UInt8] = []
            return try! r.accept(into: &out, maxBytes: 1024)
        }
        guard case .recvBody(let r) = reply.proceed() else { fatalError("expected RecvBody") }
        return r
    }

    private func readAll(_ reply: inout Reply<ReplyState.RecvBody>) {
        var out: [UInt8] = []
        _ = try! reply.read(requestBody[...], into: &out, maxBytes: 1024)
        if !requestBody.isEmpty && !requestBody.ends(with: Array("\r\n0\r\n\r\n".utf8)) {
            var out2: [UInt8] = []
            _ = try! reply.read(b("0\r\n\r\n"), into: &out2, maxBytes: 1024)
        }
    }

    func toProvideResponse() -> Reply<ReplyState.ProvideResponse> {
        var reply = toRecvRequest()
        let (_, request) = try! reply.tryRequest(writeRequest()[...])
        precondition(request != nil)
        if hasExpect100 {
            guard case .send100(let r) = reply.proceed() else { fatalError("expected Send100") }
            var out: [UInt8] = []
            var body = try! r.accept(into: &out, maxBytes: 1024)
            readAll(&body)
            return body.proceed()
        } else if !requestBody.isEmpty {
            guard case .recvBody(var r) = reply.proceed() else { fatalError("expected RecvBody") }
            readAll(&r)
            return r.proceed()
        }
        guard case .provideResponse(let r) = reply.proceed() else { fatalError("expected ProvideResponse") }
        return r
    }

    func toSendResponse() -> Reply<ReplyState.SendResponse> {
        try! toProvideResponse().provide(response)
    }

    func toSendBody() -> Reply<ReplyState.SendBody> {
        var reply = toSendResponse()
        var out: [UInt8] = []
        _ = try! reply.write(into: &out, maxBytes: 1024)
        guard case .sendBody(let r) = reply.proceed() else {
            fatalError("Expected SendBody, got Cleanup")
        }
        return r
    }

    func toCleanup() -> Reply<ReplyState.Cleanup> {
        var reply = toSendResponse()
        var out: [UInt8] = []
        _ = try! reply.write(into: &out, maxBytes: 1024)
        switch reply.proceed() {
        case .cleanup(let r):
            return r
        case .sendBody(var r):
            if !responseBody.isEmpty {
                _ = try! r.write(responseBody[...], into: &out, maxBytes: 1024)
            }
            _ = try! r.write([], into: &out, maxBytes: 1024)
            return r.proceed()
        }
    }
}

extension Array where Element: Equatable {
    func ends(with suffix: [Element]) -> Bool {
        count >= suffix.count && Array(self[(count - suffix.count)...]) == suffix
    }
}

/// Whether a noncopyable optional is `nil`. `#expect` cannot take noncopyable values.
func isNil<T: ~Copyable>(_ x: consuming T?) -> Bool {
    switch consume x {
    case .none: true
    case .some: false
    }
}

/// Builds a request head the way the crate's tests use `Request::builder()`.
func request(
    _ method: String,
    _ uri: String,
    version: Version = .http11,
    _ headers: [(String, String)] = []
) -> RequestHead {
    var map = HeaderMap<HeaderValue>()
    for (k, v) in headers {
        _ = map.append(try! HeaderValue(v), for: try! HeaderName(k))
    }
    return RequestHead(method: try! Method(method), uri: try! URI(uri), version: version, headers: map)
}

/// Writes the whole request head of a fresh call and returns it as text.
func writeHead(_ call: inout Call<CallState.SendRequest>, maxBytes: Int = 1024) throws(HTTP1Error) -> String {
    var out: [UInt8] = []
    _ = try call.write(into: &out, maxBytes: maxBytes)
    return str(out)
}
