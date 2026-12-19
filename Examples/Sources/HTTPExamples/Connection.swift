// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

import Bytes
import HTTP
import HTTPDate
import Net

/// A stream plus the bytes read from it that the state machine has not consumed yet.
///
/// The state machine never reads the socket. It reports how many bytes of
/// `pending` it used; whatever is left (the rest of a body, or a pipelined
/// request) stays here for the next step.
struct Connection: ~Copyable {
    let stream: TCPStream
    let id: Int
    var pending: [UInt8] = []
    private var incoming = Bytes()
    private var date: (seconds: UInt64, value: HeaderValue)?

    init(_ stream: TCPStream, id: Int = 0) {
        self.stream = stream
        self.id = id
    }

    /// Reads more bytes into `pending`. Returns false at end of stream.
    mutating func fill() async throws(NetError) -> Bool {
        incoming.removeAll(keepingCapacity: true)
        guard try await stream.read(into: &incoming) > 0 else { return false }
        pending.append(contentsOf: incoming)
        return true
    }

    /// Like ``fill()``, but throws `NetError.timedOut` after `timeout` with nothing read.
    mutating func fill(timeout: Duration?) async throws(NetError) -> Bool {
        guard let timeout else { return try await fill() }
        let stream = self.stream
        let bytes = try await withTimeout(timeout) { () throws(NetError) in try await stream.read() }
        guard !bytes.isEmpty else { return false }
        pending.append(contentsOf: bytes.array)
        return true
    }

    /// Drops the first `count` pending bytes.
    mutating func consume(_ count: Int) {
        if count == pending.count {
            pending.removeAll(keepingCapacity: true)
        } else if count > 0 {
            pending.removeFirst(count)
        }
    }

    /// The current time as a `Date` header value, formatted at most once a second.
    mutating func dateHeader() -> HeaderValue {
        let now = HTTPDate.now()
        if let date, date.seconds == now.secondsSinceEpoch { return date.value }
        let value = try! HeaderValue(bytes: now.imfFixdateBytes)
        date = (now.secondsSinceEpoch, value)
        return value
    }

    func write(_ bytes: [UInt8]) async throws(NetError) {
        if !bytes.isEmpty { try await stream.write(bytes) }
    }
}
