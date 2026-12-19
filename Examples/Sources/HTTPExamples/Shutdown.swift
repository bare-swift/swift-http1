// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

import Net
import Synchronization

/// Graceful shutdown for ``Server``.
///
/// After ``begin()``, the server stops accepting, closes connections that are idle
/// between requests, lets requests already being served finish (their responses carry
/// `connection: close`), and then `Server.serve` returns.
public final class Shutdown: Sendable {
    private struct State {
        var draining = false
        var listeners: [TCPListener] = []
        var idle: [Int: TCPStream] = [:]
        var nextID = 0
    }

    private let state = Mutex(State())

    public init() {}

    /// Whether ``begin()`` has been called.
    public var isDraining: Bool { state.withLock { $0.draining } }

    /// Starts draining. Calling it again does nothing.
    public func begin() {
        let (listeners, idle) = state.withLock { state -> ([TCPListener], [TCPStream]) in
            guard !state.draining else { return ([], []) }
            state.draining = true
            let idle = Array(state.idle.values)
            state.idle = [:]
            return (state.listeners, idle)
        }
        for listener in listeners { listener.close() }
        for stream in idle { stream.close() }
    }

    /// Closes `listener` on ``begin()``, or now if draining already started.
    func watch(_ listener: TCPListener) {
        let draining = state.withLock { state in
            if !state.draining { state.listeners.append(listener) }
            return state.draining
        }
        if draining { listener.close() }
    }

    /// A new connection's id.
    func connectionID() -> Int {
        state.withLock { state in
            defer { state.nextID += 1 }
            return state.nextID
        }
    }

    /// Marks a connection idle (waiting for its next request), so ``begin()`` closes it.
    /// Returns false if draining already started; the connection should close.
    func markIdle(_ id: Int, _ stream: TCPStream) -> Bool {
        state.withLock { state in
            guard !state.draining else { return false }
            state.idle[id] = stream
            return true
        }
    }

    /// Marks a connection busy again, once a request has started to arrive.
    func markBusy(_ id: Int) {
        _ = state.withLock { $0.idle.removeValue(forKey: id) }
    }
}
