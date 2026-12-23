// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

import HTTP

/// A response head plus the headers the state machine adds to it.
/// Added headers are written first. The crate's `server::amended::AmendedResponse`.
struct AmendedResponse: Sendable {
    var response: ResponseHead
    var added: [(name: HeaderName, value: HeaderValue)] = []

    init(_ response: ResponseHead) { self.response = response }

    var prelude: (Version, StatusCode) { (response.version, response.status) }

    mutating func setHeader(_ name: HeaderName, _ value: HeaderValue) {
        added.append((name, value))
    }

    /// Added headers, then the response's own, in order.
    var headers: [(name: HeaderName, value: HeaderValue)] {
        var all = added
        for h in response.headers { all.append(h) }
        return all
    }

    var headersCount: Int { added.count + response.headers.count }

    func values(_ key: HeaderName) -> [HeaderValue] {
        if added.isEmpty { return response.headers.values(for: key) }
        return added.filter { $0.name == key }.map(\.value) + response.headers.values(for: key)
    }

    /// Whether a `key` header, added or the response's own, holds `token`.
    func has(_ key: HeaderName, _ token: String) -> Bool {
        values(key).contains { headerValue($0, hasToken: token) }
    }

    func analyze(_ wantedMode: BodyWriter) throws(HTTP1Error) -> (bodyMode: BodyWriter, resBodyHeader: Bool) {
        let lengths = values(.contentLength)
        if lengths.count > 1 { throw .tooManyContentLengthHeaders }
        // We control what we send: a single header line holding a single number.
        // A comma separated list must not reach the wire.
        let contentLength = try lengths.first.map { v throws(HTTP1Error) in try parseContentLengthValue(Array(v.bytes)) }
        let hasChunked = values(.transferEncoding).contains { headerValue($0, hasToken: "chunked") }
        // RFC 9112 section 6.1: a sender MUST NOT send Content-Length with Transfer-Encoding.
        if hasChunked && contentLength != nil { throw .conflictingBodyHeaders }
        if hasChunked { return (.chunked(), true) }
        if let n = contentLength { return (.sized(n), true) }
        return (wantedMode, false)
    }

    mutating func removeTransferEncoding() {
        added.removeAll { $0.name == .transferEncoding }
        _ = response.headers.removeValues(for: .transferEncoding)
    }

    mutating func removeKeepAlive() {
        var kept: [(name: HeaderName, value: HeaderValue)] = []
        for h in added {
            if h.name != .connection {
                kept.append(h)
            } else if let v = removeKeepAliveToken(h.value) {
                kept.append((h.name, v))
            }
        }
        added = kept
        if response.headers.contains(.connection) {
            for value in response.headers.removeValues(for: .connection) {
                if let v = removeKeepAliveToken(value) {
                    added.append((.connection, v))
                }
            }
        }
    }
}

/// Removes the `keep-alive` token from a `Connection` value. Returns the
/// value to keep, or `nil` when nothing is left.
private func removeKeepAliveToken(_ value: HeaderValue) -> HeaderValue? {
    guard let text = try? value.string() else { return value }
    let tokens = text.split(separator: ",", omittingEmptySubsequences: false).map(trimWhitespace)
    if !tokens.contains(where: { equalsLowercaseASCII($0.utf8, "keep-alive") }) { return value }
    let rest = tokens.filter { !equalsLowercaseASCII($0.utf8, "keep-alive") && !$0.isEmpty }
    if rest.isEmpty { return nil }
    // Valid header tokens joined by ", " stay a valid header value.
    return try? HeaderValue(rest.joined(separator: ", "))
}
