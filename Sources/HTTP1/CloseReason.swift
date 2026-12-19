// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

/// Reasons for closing an HTTP connection after a request/response cycle.
public enum CloseReason: Sendable, Hashable {
    /// Client sent `connection: close`.
    case clientConnectionClose
    /// Server sent `connection: close`.
    case serverConnectionClose
    /// HTTP/1.0 response did not opt in to persistent connections (RFC 9112 §9.3).
    case http10DefaultClose
    /// The server answered an `Expect: 100-continue` request with some other response.
    case not100Continue
    /// Protocol upgrade via `101 Switching Protocols`. The connection is open,
    /// but it now speaks another protocol and must not be reused for HTTP/1.1.
    case protocolSwitch
    /// A successful `CONNECT` turned the connection into a tunnel (RFC 9112 §6.3).
    case connectTunnel
    /// The response body is close delimited: it ends when the connection closes.
    case closeDelimitedBody
    /// The server responded before receiving the entire request body.
    case unreadRequestBody

    /// A short English explanation, as `ureq-proto` gives it.
    public var explanation: String {
        switch self {
        case .unreadRequestBody: "request body was not fully received"
        case .clientConnectionClose: "client sent Connection: close"
        case .serverConnectionClose: "server sent Connection: close"
        case .http10DefaultClose: "server sent HTTP/1.0 without keep-alive"
        case .not100Continue: "non-100 response before body"
        case .protocolSwitch: "protocol switched via 101"
        case .connectTunnel: "protocol switched via CONNECT"
        case .closeDelimitedBody: "response body is close delimited"
        }
    }
}

/// The crate's `ArrayVec<CloseReason, 4>`: at most four distinct reasons, in
/// the order they were recorded.
struct CloseReasons: Sendable {
    private(set) var reasons: [CloseReason] = []

    var isEmpty: Bool { reasons.isEmpty }
    var first: CloseReason? { reasons.first }

    mutating func record(_ reason: CloseReason) {
        if reasons.contains(reason) || reasons.count >= 4 { return }
        reasons.append(reason)
    }
}
