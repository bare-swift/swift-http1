// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

import Bytes
import HTTP
import HTTPDate
import Net
import Testing

@testable import HTTPExamples

/// Starts `Server` on a free port, runs `body` against it, then stops it.
private func withServer<R>(_ body: (SocketAddress) async throws -> R) async throws -> R {
    let listener = try TCPListener.bind(.v4(.loopback, port: 0))
    let server = Task { await Server.serve(listener) }
    let address = try listener.localAddress
    do {
        let result = try await body(address)
        listener.close()
        _ = await server.value
        return result
    } catch {
        listener.close()
        _ = await server.value
        throw error
    }
}

/// Sends raw bytes, half-closes, and returns everything the server wrote.
private func exchange(_ request: String) async throws -> String {
    try await withServer { address in
        let stream = try await TCPStream.connect(to: address)
        defer { stream.close() }
        try await stream.write(Array(request.utf8))
        try stream.shutdown(.write)
        let reply = try await stream.readToEnd()
        return String(decoding: reply.array, as: UTF8.self)
    }
}

/// U3: HTTPHello's routes, served through swift-http1.
@Suite struct ServeTests {
    @Test func getRoot() async throws {
        let reply = try await exchange("GET / HTTP/1.1\r\nhost: x\r\nconnection: close\r\n\r\n")
        #expect(reply.hasPrefix("HTTP/1.1 200 OK\r\n"))
        #expect(reply.hasSuffix("\r\n\r\nHello, world!\n"))
    }

    @Test func keepAliveThenClose() async throws {
        let reply = try await exchange(
            "GET / HTTP/1.1\r\nhost: x\r\n\r\nGET /missing HTTP/1.1\r\nhost: x\r\n\r\nGET / HTTP/1.0\r\n\r\n")
        #expect(reply.hasPrefix("HTTP/1.1 200 OK\r\n"))
        #expect(reply.contains("HTTP/1.1 404 Not Found"))
        // An HTTP/1.0 request is answered as HTTP/1.0, and the connection closes after it.
        #expect(reply.contains("HTTP/1.0 200 OK"))
    }

    @Test func badRequest() async throws {
        let reply = try await exchange("GET / HTTP/9.9\r\n\r\n")
        #expect(reply.hasPrefix("HTTP/1.1 400 Bad Request"))
    }

    @Test func responsesCarryDate() async throws {
        let (head, _) = try await withServer { address in
            try await Client.fetch(RequestHead(method: .get, uri: try URI("http://\(address)/")))
        }
        let value = try #require(head.headers[.date])
        let date = try HTTPDate(bytes: value.bytes)
        let now = HTTPDate.now().secondsSinceEpoch
        #expect(date.secondsSinceEpoch <= now && now - date.secondsSinceEpoch < 60)
    }

    @Test func headIsAnsweredWithoutBody() async throws {
        let reply = try await exchange("HEAD / HTTP/1.1\r\nhost: x\r\nconnection: close\r\n\r\n")
        #expect(reply.hasPrefix("HTTP/1.1 200 OK\r\n"))
        #expect(reply.contains("content-length: 14\r\n"))
        #expect(reply.hasSuffix("\r\n\r\n"))
    }

    @Test func chunkedRequestBodyThenNextRequest() async throws {
        // The case HTTPHello got wrong: the chunked body must not be read as a request.
        let reply = try await exchange(
            "POST /echo HTTP/1.1\r\nhost: x\r\ntransfer-encoding: chunked\r\n\r\n"
                + "7\r\nGET /x \r\n6\r\nHTTP/1\r\n0\r\n\r\n"
                + "GET / HTTP/1.1\r\nhost: x\r\nconnection: close\r\n\r\n")
        #expect(reply.hasPrefix("HTTP/1.1 200 OK\r\n"))
        #expect(reply.contains("content-length: 13\r\n"))
        #expect(reply.contains(" GMT\r\n\r\nGET /x HTTP/1"))
        #expect(reply.ranges(of: "HTTP/1.1 200 OK").count == 2)
        #expect(!reply.contains("404"))
    }

    @Test func expect100Continue() async throws {
        let reply = try await exchange(
            "POST /echo HTTP/1.1\r\nhost: x\r\nexpect: 100-continue\r\ncontent-length: 2\r\nconnection: close\r\n\r\nhi")
        #expect(reply.hasPrefix("HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\n"))
        #expect(reply.hasSuffix("\r\n\r\nhi"))
    }

    @Test func smugglingShapeIsRejected() async throws {
        let reply = try await exchange(
            "POST /echo HTTP/1.1\r\nhost: x\r\ncontent-length: 3\r\ntransfer-encoding: chunked\r\n\r\n0\r\n\r\n")
        #expect(reply.hasPrefix("HTTP/1.1 400 Bad Request"))
        #expect(reply.ranges(of: "HTTP/1.1").count == 1)
    }

    @Test func headTooLargeIs431() async throws {
        let reply = try await exchange("GET / HTTP/1.1\r\nhost: x\r\nx-big: \(String(repeating: "a", count: 70_000))\r\n\r\n")
        #expect(reply.hasPrefix("HTTP/1.1 431 Request Header Fields Too Large"))
    }
}

/// U4: a client GET through swift-http1 against Serve, in the same test run.
@Suite struct FetchTests {
    @Test func fetchRoot() async throws {
        let (head, body) = try await withServer { address in
            try await Client.fetch(RequestHead(method: .get, uri: try URI("http://\(address)/")))
        }
        #expect(head.status == .ok)
        #expect(head.headers[.contentType] == "text/plain")
        #expect(body == Routes.hello)
    }

    @Test func fetchMissing() async throws {
        let (head, body) = try await withServer { address in
            try await Client.fetch(RequestHead(method: .get, uri: try URI("http://\(address)/missing")))
        }
        #expect(head.status == .notFound)
        #expect(body.isEmpty)
    }

    @Test func postEcho() async throws {
        let payload = Array(repeating: UInt8(ascii: "z"), count: 100_000)
        let (head, body) = try await withServer { address in
            var request = RequestHead(method: .post, uri: try URI("http://\(address)/echo"))
            request.headers.insert(HeaderValue(payload.count), for: .contentLength)
            return try await Client.fetch(request, body: payload)
        }
        #expect(head.status == .ok)
        #expect(body == payload)
    }

    @Test func postChunkedEcho() async throws {
        let payload = Array("chunked upload".utf8)
        let (head, body) = try await withServer { address in
            var request = RequestHead(method: .post, uri: try URI("http://\(address)/echo"))
            request.headers.insert(HeaderValue(static: "chunked"), for: .transferEncoding)
            return try await Client.fetch(request, body: payload)
        }
        #expect(head.status == .ok)
        #expect(body == payload)
    }
}

/// Graceful shutdown and the idle timeout (gate 48–49, Phase 51).
@Suite struct ShutdownTests {
    @Test func idleConnectionIsClosedAfterTimeout() async throws {
        let listener = try TCPListener.bind(.v4(.loopback, port: 0))
        let server = Task { await Server.serve(listener, options: .init(idleTimeout: .milliseconds(100))) }
        let stream = try await TCPStream.connect(to: try listener.localAddress)
        defer { stream.close() }
        let clock = ContinuousClock()
        let start = clock.now
        // Nothing is sent; the server closes the connection, so the read sees end of stream.
        #expect(try await stream.read().isEmpty)
        #expect(clock.now - start < .seconds(5))
        listener.close()
        await server.value
    }

    @Test func shutdownClosesIdleConnectionsAndReturns() async throws {
        let shutdown = Shutdown()
        let listener = try TCPListener.bind(.v4(.loopback, port: 0))
        let address = try listener.localAddress
        let server = Task { await Server.serve(listener, options: .init(idleTimeout: nil, shutdown: shutdown)) }

        // A keep-alive connection that has finished one request and is now idle.
        let stream = try await TCPStream.connect(to: address)
        defer { stream.close() }
        try await stream.write(Array("GET / HTTP/1.1\r\nhost: x\r\n\r\n".utf8))
        var reply: [UInt8] = []
        while !String(decoding: reply, as: UTF8.self).hasSuffix("Hello, world!\n") {
            reply += try await stream.read().array
        }

        shutdown.begin()
        await server.value  // returns: the listener and the idle connection were closed
        #expect(try await stream.read().isEmpty)
        await #expect(throws: NetError.self) { _ = try await TCPStream.connect(to: address) }
    }

    @Test func requestInFlightFinishesWithConnectionClose() async throws {
        let shutdown = Shutdown()
        let started = AsyncStream<Void>.makeStream()
        let listener = try TCPListener.bind(.v4(.loopback, port: 0))
        let address = try listener.localAddress
        let server = Task {
            await Server.serve(listener, options: .init(idleTimeout: nil, shutdown: shutdown)) { head, body in
                started.continuation.yield()
                try? await Task.sleep(for: .milliseconds(200))
                return await Routes.handle(head, body)
            }
        }
        let stream = try await TCPStream.connect(to: address)
        defer { stream.close() }
        try await stream.write(Array("GET / HTTP/1.1\r\nhost: x\r\n\r\n".utf8))
        var iterator = started.stream.makeAsyncIterator()
        _ = await iterator.next()

        shutdown.begin()  // while the handler is still running
        let reply = String(decoding: try await stream.readToEnd().array, as: UTF8.self)
        #expect(reply.hasPrefix("HTTP/1.1 200 OK\r\n"))
        #expect(reply.lowercased().contains("connection: close\r\n"))
        #expect(reply.hasSuffix("Hello, world!\n"))
        await server.value
    }

    @Test func shutdownBeforeServeClosesTheListener() async throws {
        let shutdown = Shutdown()
        shutdown.begin()
        let listener = try TCPListener.bind(.v4(.loopback, port: 0))
        await Server.serve(listener, options: .init(shutdown: shutdown))
        #expect(shutdown.isDraining)
    }
}
