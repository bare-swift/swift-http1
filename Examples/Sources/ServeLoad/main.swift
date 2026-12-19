// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

// HTTPHello's in-process load test, against Serve, so CI needs no wrk. It starts the server on a free port, opens
// `connections` keep-alive connections, sends `requests` GET requests over each, checks every
// response, and prints requests per second and latency percentiles.
//
//   swift run -c release ServeLoad [connections] [requests-per-connection]

import Bytes
import HTTPExamples
import Net

let arguments = CommandLine.arguments.dropFirst().compactMap { Int($0) }
let connections = arguments.first ?? 64
let requestsPerConnection = arguments.dropFirst().first ?? 500

let listener = try TCPListener.bind(.v4(.loopback, port: 0), backlog: 1024)
let address = try listener.localAddress
let server = Task { await Server.serve(listener) }

let request = Array("GET / HTTP/1.1\r\nHost: localhost\r\n\r\n".utf8)
// Every byte is checked except the 29 of the Date value, which changes each second.
let expectedHead = Array("HTTP/1.1 200 OK\r\ncontent-type: text/plain\r\ncontent-length: \(Routes.hello.count)\r\ndate: ".utf8)
let expectedTail = Array(" GMT\r\n\r\n".utf8) + Routes.hello
let expectedCount = expectedHead.count + 25 + expectedTail.count

let clock = ContinuousClock()
let start = clock.now
let latencies = try await withThrowingTaskGroup(of: [Duration].self) { group in
    for _ in 0..<connections {
        group.addTask {
            let stream = try await TCPStream.connect(to: address)
            defer { stream.close() }
            try stream.setNoDelay(true)
            var samples: [Duration] = []
            samples.reserveCapacity(requestsPerConnection)
            var buffer = Bytes()
            for _ in 0..<requestsPerConnection {
                let sent = clock.now
                try await stream.write(request)
                buffer.removeAll(keepingCapacity: true)
                while buffer.count < expectedCount {
                    guard try await stream.read(into: &buffer) > 0 else { throw NetError.closed }
                }
                let reply = buffer.array
                guard reply.count == expectedCount, reply.starts(with: expectedHead),
                    reply.suffix(expectedTail.count).elementsEqual(expectedTail)
                else { fatalError("unexpected response: \(buffer.array)") }
                samples.append(clock.now - sent)
            }
            return samples
        }
    }
    var all: [Duration] = []
    for try await samples in group { all += samples }
    return all
}
let elapsed = clock.now - start
listener.close()
_ = await server.value

let sorted = latencies.sorted()
func percentile(_ p: Double) -> Duration { sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))] }
func micros(_ d: Duration) -> Int64 { d.components.seconds * 1_000_000 + d.components.attoseconds / 1_000_000_000_000 }
let seconds = Double(micros(elapsed)) / 1_000_000
print("requests: \(sorted.count) over \(connections) connections in \(micros(elapsed) / 1000) ms")
print("throughput: \(Int(Double(sorted.count) / seconds)) req/s")
print("latency: p50 \(micros(percentile(0.5))) us, p99 \(micros(percentile(0.99))) us, max \(micros(sorted.last!)) us")
