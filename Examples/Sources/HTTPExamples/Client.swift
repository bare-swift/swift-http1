// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

import HTTP
import HTTP1
import Net

/// A one-shot HTTP/1.1 client: one request on a fresh connection.
public enum Client {
    public enum Failure: Error {
        case net(NetError)
        case http(HTTP1Error)
        case uri(String)
        case closedEarly
    }

    /// Sends `request` with `body` and returns the response head and body.
    ///
    /// The URI's host must be an IP address: swift-net has no resolver.
    /// Redirects are returned, not followed.
    public static func fetch(_ request: RequestHead, body: [UInt8] = []) async throws(Failure) -> (ResponseHead, [UInt8]) {
        guard let host = request.uri.host, let ip = IPAddress(host) else { throw .uri("host must be an IP address") }
        let port = request.uri.port ?? (request.uri.scheme == .https ? 443 : 80)
        let stream: TCPStream
        do { stream = try await TCPStream.connect(to: SocketAddress(ip, port: port)) } catch { throw .net(error) }
        defer { stream.close() }
        var connection = Connection(stream)
        do {
            return try await exchange(request, body: body, &connection)
        } catch let error as HTTP1Error {
            throw .http(error)
        } catch let error as NetError {
            throw .net(error)
        } catch let error as Failure {
            throw error
        } catch {
            fatalError("unexpected error \(error)")
        }
    }

    static func exchange(_ request: RequestHead, body: [UInt8], _ connection: inout Connection) async throws -> (ResponseHead, [UInt8]) {
        var output: [UInt8] = []

        // 1. The request head and body.
        var call = Call(request: request).proceed()
        _ = try call.write(into: &output)
        var recv: Call<CallState.RecvResponse>
        switch try call.proceed() {
        case .sendBody(var send)?:
            var input = body[...]
            while !input.isEmpty {
                let (used, _) = try send.write(input, into: &output)
                input = input.dropFirst(used)
            }
            _ = try send.write([], into: &output)
            guard let r = send.proceed() else { throw Failure.closedEarly }
            recv = r
        case .await100?:
            throw Failure.uri("Expect: 100-continue is not supported by this example")
        case .recvResponse(let r)?:
            recv = r
        case nil:
            throw Failure.closedEarly
        }
        try await connection.write(output)

        // 2. The response head. 1xx responses are consumed and skipped.
        var head: ResponseHead
        while true {
            let (used, response) = try recv.tryResponse(connection.pending[...], allowPartialRedirect: false)
            connection.consume(used)
            if let response {
                head = response
                break
            }
            if used == 0 { guard try await connection.fill() else { throw Failure.closedEarly } }
        }

        // 3. The response body.
        var responseBody: [UInt8] = []
        guard let next = recv.proceed() else { throw Failure.closedEarly }
        switch consume next {
        case .recvBody(var body):
            while true {
                let (used, produced) = try body.read(connection.pending[...], into: &responseBody)
                connection.consume(used)
                if body.isEndedChunked || (body.canProceed && body.bodyMode != .closeDelimited) { break }
                if used == 0 && produced == 0 {
                    guard try await connection.fill() else {
                        if body.bodyMode == .closeDelimited { break }
                        throw Failure.closedEarly
                    }
                }
            }
        case .redirect:
            break
        case .cleanup:
            break
        }
        return (head, responseBody)
    }
}
