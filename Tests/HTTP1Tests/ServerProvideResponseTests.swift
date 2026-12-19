// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

import HTTP
import Testing

@testable import HTTP1

/// Port of `server/test/state_provide_response.rs`.
@Suite struct ServerProvideResponseTests {
    private func check(_ reply: borrowing Reply<ReplyState.SendResponse>, status: UInt16) {
        let hasResponse = reply.inner.response != nil
        let hasWriter = reply.inner.state.writer != nil
        let actual = reply.inner.response?.prelude.1.code
        #expect(hasResponse)
        #expect(hasWriter)
        #expect(actual == status)
    }

    private func headers(_ reply: borrowing Reply<ReplyState.SendResponse>) -> [(String, String)] {
        (reply.inner.response?.headers ?? []).map { ($0.name.rawValue, $0.value.description) }
    }

    @Test func provideSuccessfulResponse() throws {
        let reply = try Scenario.get("/path").toProvideResponse().provide(response(200, [("content-type", "text/plain")]))
        check(reply, status: 200)
    }

    @Test func provideErrorResponse() throws {
        let reply = try Scenario.get("/path").toProvideResponse().provide(response(404, [("content-type", "text/plain")]))
        check(reply, status: 404)
    }

    let expectScenario = Scenario.post("/path").header("expect", "100-continue").header("transfer-encoding", "chunked")

    @Test func provideResponseAfterReject100() throws {
        let reply = try expectScenario.toSend100().reject().provide(response(400, [("content-type", "text/plain")]))
        check(reply, status: 400)
    }

    @Test func provideFinalNonErrorResponseAfterReject100() throws {
        for status: UInt16 in [200, 302, 304] {
            let reply = try expectScenario.toSend100().reject().provide(response(status, [("content-length", "0")]))
            let actual = reply.inner.response?.prelude.1.code
            #expect(actual == status)
        }
    }

    @Test func errorWhenProvidingInformationalAfterReject100() {
        for status: UInt16 in [100, 102, 103] {
            let reply = expectScenario.toSend100().reject()
            var err: HTTP1Error?
            do { _ = try reply.provide(response(status)) } catch { err = error }
            #expect(err == .badReject100Status(try! StatusCode(status)))
        }
    }

    @Test func provideResponseWithContentLength() throws {
        let reply = try Scenario.get("/path").toProvideResponse().provide(
            response(200, [("content-type", "text/plain"), ("content-length", "11")]))
        check(reply, status: 200)
        let h = headers(reply)
        #expect(h.contains { $0.0 == "content-length" && $0.1 == "11" })
    }

    @Test func provideResponseWithChunkedEncoding() throws {
        let reply = try Scenario.get("/path").toProvideResponse().provide(
            response(200, [("content-type", "text/plain"), ("transfer-encoding", "chunked")]))
        check(reply, status: 200)
        let h = headers(reply)
        #expect(h.contains { $0.0 == "transfer-encoding" && $0.1 == "chunked" })
    }

    private func provideError(_ scenario: Scenario, _ res: ResponseHead) -> HTTP1Error? {
        let reply = scenario.toProvideResponse()
        do {
            _ = try reply.provide(res)
            return nil
        } catch {
            return error
        }
    }

    @Test func provideResponseWithSignedContentLengthIsRejected() {
        #expect(provideError(.get("/path"), response(200, [("content-length", "+42")])) == .badContentLengthHeader)
    }

    @Test func provideResponseWithContentLengthListIsRejected() {
        let err = provideError(.get("/path"), response(200, [("content-length", "42, 42")]))
        #expect(err == .badContentLengthHeader || err == .tooManyContentLengthHeaders)
    }

    @Test func representationHeadersWithoutBody() throws {
        for (method, status) in [("HEAD", UInt16(200)), ("GET", 304)] {
            for (name, value) in [("content-length", "1048576"), ("transfer-encoding", "chunked"), ("content-length", "0")] {
                var reply = try Scenario.request(method, "/").toProvideResponse().provide(response(status, [(name, value)]))
                var output: [UInt8] = []
                _ = try reply.write(into: &output, maxBytes: 1024)
                let head = str(output)
                #expect(head.contains("\(name): \(value)\r\n"))
                #expect(head.hasSuffix("\r\n\r\n"))
                let finished = reply.isFinished
                #expect(finished)
                guard case .cleanup = reply.proceed() else {
                    Issue.record("\(method) \(status) \(name)")
                    continue
                }
            }
        }
    }

    @Test func representationHeadersRejectContentLengthAndTransferEncodingTogether() {
        for (method, status) in [("HEAD", UInt16(200)), ("GET", 304)] {
            let err = provideError(
                .request(method, "/"),
                response(status, [("content-length", "1048576"), ("transfer-encoding", "chunked")]))
            #expect(err != nil, "\(method) \(status) must reject conflicting framing headers")
        }
    }

    @Test func forbiddenStatusBodyHeadersStillRejected() {
        for method in ["GET", "HEAD"] {
            for status: UInt16 in [100, 101, 204] {
                #expect(
                    provideError(.request(method, "/"), response(status, [("content-length", "1048576")])) == .bodyNotAllowed)
            }
        }
    }

    @Test func zeroLengthResponseSkipsSendBody() throws {
        for (method, status) in [("GET", UInt16(200)), ("GET", 404), ("DELETE", 200)] {
            var reply = try Scenario.request(method, "/").toProvideResponse().provide(
                response(status, [("content-length", "0")]))
            var output: [UInt8] = []
            _ = try reply.write(into: &output, maxBytes: 1024)
            #expect(str(output).contains("content-length: 0\r\n"))
            let finished = reply.isFinished
            #expect(finished)
            guard case .cleanup(let cleanup) = reply.proceed() else {
                Issue.record("\(method) \(status) should go straight to Cleanup")
                continue
            }
            let mustClose = cleanup.mustCloseConnection
            #expect(!mustClose)
        }
    }
}
