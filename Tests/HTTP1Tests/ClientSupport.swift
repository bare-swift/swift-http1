// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

import HTTP
import Testing

@testable import HTTP1

/// The crate's `client::test::scenario::Scenario`: drives a ``Call`` to a given state.
struct ClientScenario {
    var request: RequestHead
    var headersAmend: [(String, String)] = []
    var sendBody: [UInt8] = []
    var response = ResponseHead()
    var recvBody: [UInt8] = []

    static func method(_ m: String, _ uri: String) -> ClientScenario { ClientScenario(request: HTTP1Tests.request(m, uri)) }
    static func get(_ uri: String) -> ClientScenario { method("GET", uri) }
    static func head(_ uri: String) -> ClientScenario { method("HEAD", uri) }
    static func post(_ uri: String) -> ClientScenario { method("POST", uri) }
    static func put(_ uri: String) -> ClientScenario { method("PUT", uri) }
    static func options(_ uri: String) -> ClientScenario { method("OPTIONS", uri) }
    static func delete(_ uri: String) -> ClientScenario { method("DELETE", uri) }
    static func trace(_ uri: String) -> ClientScenario { method("TRACE", uri) }
    static func connect(_ uri: String) -> ClientScenario { method("CONNECT", uri) }
    static func patch(_ uri: String) -> ClientScenario { method("PATCH", uri) }

    func header(_ key: String, _ value: String) -> ClientScenario {
        var s = self
        _ = s.request.headers.append(try! HeaderValue(value), for: try! HeaderName(key))
        return s
    }

    func version(_ v: Version) -> ClientScenario {
        var s = self
        s.request.version = v
        return s
    }

    func sendBody(_ body: String, chunked: Bool) -> ClientScenario {
        var s = self
        s.sendBody = Array(body.utf8)
        s.headersAmend.append(chunked ? ("transfer-encoding", "chunked") : ("content-length", String(body.utf8.count)))
        return s
    }

    func redirect(_ status: UInt16, _ location: String) -> ClientScenario {
        response(HTTP1Tests.response(status, [("location", location), ("content-length", "0")]))
    }

    func response(_ r: ResponseHead) -> ClientScenario {
        var s = self
        s.response = r
        return s
    }

    func recvBody(_ body: String, chunked: Bool) -> ClientScenario {
        var s = self
        s.recvBody = Array(body.utf8)
        _ = s.response.headers.removeValues(for: .contentLength)
        if chunked {
            _ = s.response.headers.append(HeaderValue(static: "chunked"), for: .transferEncoding)
        } else {
            _ = s.response.headers.append(HeaderValue(body.utf8.count), for: .contentLength)
        }
        return s
    }

    func writeResponse() -> [UInt8] {
        var out = "\(response.version) \(response.status.code) \(response.status.canonicalReason!)\r\n"
        for (k, v) in response.headers { out += "\(k.rawValue): \(v.description)\r\n" }
        out += "\r\n"
        return Array(out.utf8)
    }

    func toPrepare() -> Call<CallState.Prepare> {
        var call = Call(request: request)
        for (k, v) in headersAmend { try! call.header(k, v) }
        return call
    }

    func toSendRequest() -> Call<CallState.SendRequest> { toPrepare().proceed() }

    func toSendBody() -> Call<CallState.SendBody> {
        var call = toSendRequest()
        var out: [UInt8] = []
        _ = try! call.write(into: &out, maxBytes: 1024)
        guard case .sendBody(let c)? = try! call.proceed() else { fatalError("Incorrect scenario not leading to toSendBody()") }
        return c
    }

    func toAwait100() -> Call<CallState.Await100> {
        var call = toSendRequest()
        var out: [UInt8] = []
        _ = try! call.write(into: &out, maxBytes: 1024)
        guard case .await100(let c)? = try! call.proceed() else { fatalError("Incorrect scenario not leading to toAwait100()") }
        return c
    }

    func toRecvResponse() -> Call<CallState.RecvResponse> {
        var call = toSendRequest()
        var out: [UInt8] = []
        _ = try! call.write(into: &out, maxBytes: 1024)
        if call.inner.state.writer.hasBody {
            var body: Call<CallState.SendBody>
            if call.inner.await100Continue {
                guard case .await100(let a)? = try! call.proceed() else { fatalError() }
                guard case .sendBody(let s) = a.proceed() else { fatalError() }
                body = s
            } else {
                guard case .sendBody(let s)? = try! call.proceed() else { fatalError() }
                body = s
            }
            var input = sendBody[...]
            while !input.isEmpty {
                var o: [UInt8] = []
                let (used, _) = try! body.write(input, into: &o, maxBytes: 1024)
                input = input.dropFirst(used)
            }
            var o: [UInt8] = []
            _ = try! body.write([], into: &o, maxBytes: 1024)
            return body.proceed()!
        }
        guard case .recvResponse(let r)? = try! call.proceed() else { fatalError() }
        return r
    }

    func toRecvBody() -> Call<CallState.RecvBody> {
        var call = toRecvResponse()
        _ = try! call.tryResponse(writeResponse()[...], allowPartialRedirect: true)
        guard case .recvBody(let r)? = call.proceed() else { fatalError("Incorrect scenario not leading to toRecvBody()") }
        return r
    }

    func toRedirect() -> Call<CallState.Redirect> {
        var call = toRecvResponse()
        _ = try! call.tryResponse(writeResponse()[...], allowPartialRedirect: true)
        switch call.proceed()! {
        case .redirect(let r):
            return r
        case .recvBody(var b):
            var o: [UInt8] = []
            _ = try! b.read(recvBody[...], into: &o, maxBytes: 1024)
            guard case .redirect(let r)? = b.proceed() else { fatalError("Incorrect scenario not leading to toRedirect()") }
            return r
        case .cleanup:
            fatalError("Incorrect scenario not leading to toRedirect()")
        }
    }

    func toCleanup() -> Call<CallState.Cleanup> {
        var call = toRecvResponse()
        _ = try! call.tryResponse(writeResponse()[...], allowPartialRedirect: true)
        switch call.proceed()! {
        case .redirect(let r):
            return r.proceed()
        case .recvBody(var b):
            var o: [UInt8] = []
            _ = try! b.read(recvBody[...], into: &o, maxBytes: 1024)
            switch b.proceed() {
            case .redirect(let r)?: return r.proceed()
            case .cleanup(let c)?: return c
            case nil: fatalError("Incorrect scenario not leading to toCleanup()")
            }
        case .cleanup(let c):
            return c
        }
    }
}
