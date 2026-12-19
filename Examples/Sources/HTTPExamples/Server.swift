// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

import HTTP
import HTTP1
import HTTPDate
import Net

/// An HTTP/1.1 server loop: `swift-net` moves the bytes, `swift-http1` decides
/// what they mean. Each connection runs in its own task and serves requests
/// one after another until either side asks to close.
public enum Server {
    /// Answers one request. The body is already fully read.
    public typealias Handler = @Sendable (RequestHead, [UInt8]) async -> (ResponseHead, [UInt8])

    /// How a connection is served, besides the protocol limits in `ServerConfig`.
    public struct Options: Sendable {
        /// How long a keep-alive connection may wait for its next request before it is
        /// closed. `nil` waits forever.
        public var idleTimeout: Duration?
        /// Graceful shutdown, if any. See ``Shutdown``.
        public var shutdown: Shutdown?

        public init(idleTimeout: Duration? = .seconds(30), shutdown: Shutdown? = nil) {
            self.idleTimeout = idleTimeout
            self.shutdown = shutdown
        }
    }

    /// Accepts connections until the listener is closed (or `options.shutdown` begins),
    /// then returns once every connection has finished.
    public static func serve(
        _ listener: TCPListener,
        config: ServerConfig = ServerConfig(),
        options: Options = Options(),
        handler: @escaping Handler = Routes.handle
    ) async {
        // Every connection registers with a tracker while it waits for its next request.
        // One sweeper closes those idle too long, so the per-request cost is two lock
        // operations rather than a timer per read.
        var options = options
        let tracker = options.shutdown ?? Shutdown()
        options.shutdown = tracker
        tracker.watch(listener)
        let sweeper: Task<Void, Never>? = options.idleTimeout.map { timeout in
            let interval = min(timeout / 4, .seconds(1))
            return Task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: interval)
                    tracker.closeIdle(olderThan: timeout)
                }
            }
        }
        defer { sweeper?.cancel() }
        let connectionOptions = options
        await withDiscardingTaskGroup { group in
            while true {
                guard let (stream, _) = try? await listener.accept() else { return }
                group.addTask {
                    var connection = Connection(stream, id: tracker.connectionID())
                    try? await handle(&connection, config: config, options: connectionOptions, handler: handler)
                    tracker.markBusy(connection.id)
                    stream.close()
                }
            }
        }
    }

    /// Serves requests on one connection until it must close.
    static func handle(
        _ connection: inout Connection, config: ServerConfig, options: Options, handler: Handler
    ) async throws(NetError) {
        try connection.stream.setNoDelay(true)
        while true {
            guard try await serveOne(&connection, config: config, options: options, handler: handler) else { return }
        }
    }

    /// Waits for the first bytes of the next request on an idle connection. Returns
    /// false if the connection should close: the peer closed it, it stayed idle too
    /// long, or shutdown began. While it waits, the connection is registered as idle.
    static func awaitNextRequest(_ connection: inout Connection, options: Options) async throws(NetError) -> Bool {
        if let shutdown = options.shutdown {
            guard shutdown.markIdle(connection.id, connection.stream) else { return false }
        }
        defer { options.shutdown?.markBusy(connection.id) }
        do {
            return try await connection.fill()
        } catch .closed {
            return false  // closed by shutdown or by the idle timeout
        }
    }

    /// Serves one request. Returns whether the connection can be reused.
    static func serveOne(
        _ connection: inout Connection, config: ServerConfig, options: Options = Options(), handler: Handler
    ) async throws(NetError) -> Bool {
        var output: [UInt8] = []

        // 0. Between requests, the connection is idle.
        if connection.pending.isEmpty {
            guard try await awaitNextRequest(&connection, options: options) else { return false }
        }

        // 1. The request head.
        var reply = Reply(config: config)
        var head: RequestHead
        while true {
            do {
                let (used, request) = try reply.tryRequest(connection.pending[...])
                if let request {
                    connection.consume(used)
                    head = request
                    break
                }
            } catch {
                try await connection.write(errorResponse(error == .headTooLarge ? 431 : 400))
                return false
            }
            guard try await connection.fill() else { return false }
        }

        // 2. The body, if any, after `100 Continue` if the client asked for it.
        var body: [UInt8] = []
        let provide: Reply<ReplyState.ProvideResponse>
        do {
            guard let next = reply.proceed() else { return false }
            switch consume next {
            case .send100(let send100):
                var recv = try send100.accept(into: &output)
                try await connection.write(output)
                output.removeAll(keepingCapacity: true)
                guard try await readBody(&recv, &connection, into: &body) else { return false }
                provide = recv.proceed()
            case .recvBody(var recv):
                guard try await readBody(&recv, &connection, into: &body) else { return false }
                provide = recv.proceed()
            case .provideResponse(let p):
                provide = p
            }
        } catch {
            try await connection.write(errorResponse(400))
            return false
        }

        // 3. The response.
        var (response, responseBody) = await handler(head, body)
        // RFC 9110 §6.6.1: an origin server with a clock must send Date.
        if response.headers[.date] == nil {
            response.headers.insert(connection.dateHeader(), for: .date)
        }
        // While draining, tell the client this connection ends after this response.
        let draining = options.shutdown?.isDraining == true
        if draining {
            response.headers.insert(try! HeaderValue("close"), for: .connection)
        }
        do {
            var send = try provide.provide(response)
            while !send.isFinished { _ = try send.write(into: &output) }
            let cleanup: Reply<ReplyState.Cleanup>
            switch send.proceed() {
            case .sendBody(var sendBody):
                var input = responseBody[...]
                while !input.isEmpty {
                    let (used, _) = try sendBody.write(input, into: &output)
                    input = input.dropFirst(used)
                }
                _ = try sendBody.write([], into: &output)
                cleanup = sendBody.proceed()
            case .cleanup(let c):
                cleanup = c
            }
            try await connection.write(output)
            return !cleanup.mustCloseConnection && !draining
        } catch {
            try await connection.write(errorResponse(500))
            return false
        }
    }

    /// Reads the whole request body. Returns false if the peer closed early.
    static func readBody(
        _ recv: inout Reply<ReplyState.RecvBody>,
        _ connection: inout Connection,
        into body: inout [UInt8]
    ) async throws(HTTP1Error) -> Bool {
        while !recv.isEnded {
            let (used, produced) = try recv.read(connection.pending[...], into: &body)
            connection.consume(used)
            if used == 0 && produced == 0 {
                guard (try? await connection.fill()) == true else { return false }
            }
        }
        return true
    }

    static func errorResponse(_ code: UInt16) -> [UInt8] {
        let status = try! StatusCode(code)
        return Array(
            "HTTP/1.1 \(code) \(status.canonicalReason ?? "Error")\r\ncontent-length: 0\r\nconnection: close\r\n\r\n".utf8)
    }
}
