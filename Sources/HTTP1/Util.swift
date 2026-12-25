// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

import HTTP

/// Appends to a caller's buffer without letting it grow past a limit.
///
/// This is the port of the crate's `Writer` over a fixed `&mut [u8]`. A write
/// either fits completely or leaves the buffer untouched, like `try_write`.
struct Writer {
    var buffer: [UInt8]
    let start: Int
    let limit: Int

    init(buffer: inout [UInt8], maxBytes: Int) {
        self.buffer = []
        swap(&self.buffer, &buffer)
        self.start = self.buffer.count
        self.limit = max(0, maxBytes)
    }

    /// Hands the buffer back to the caller.
    mutating func finish(into buffer: inout [UInt8]) {
        swap(&self.buffer, &buffer)
    }

    /// Bytes written so far.
    var count: Int { buffer.count - start }

    /// Bytes that may still be written.
    var available: Int { limit - count }

    /// Writes `size` bytes produced by `body` if they fit; returns whether it did.
    mutating func tryWrite(size: Int, _ body: (inout [UInt8]) -> Void) -> Bool {
        guard size <= available else { return false }
        body(&buffer)
        return true
    }

    mutating func tryWrite(_ bytes: some Collection<UInt8>) -> Bool {
        tryWrite(size: bytes.count) { $0.append(contentsOf: bytes) }
    }

    mutating func tryWrite(_ string: String) -> Bool {
        tryWrite(size: string.utf8.count) { $0.append(contentsOf: string.utf8) }
    }
}

/// Runs `body` with a ``Writer`` over `output` and hands the buffer back.
func withWriter<R, E: Error>(
    _ output: inout [UInt8],
    maxBytes: Int,
    _ body: (inout Writer) throws(E) -> R
) throws(E) -> R {
    var w = Writer(buffer: &output, maxBytes: maxBytes)
    defer { w.finish(into: &output) }
    return try body(&w)
}

/// Index of the first `\r` if it is directly followed by `\n`, relative to the slice start.
func findCRLF(_ b: ArraySlice<UInt8>) -> Int? {
    guard let cr = b.firstIndex(of: UInt8(ascii: "\r")) else { return nil }
    let next = b.index(after: cr)
    guard next < b.endIndex else { return nil }
    return b[next] == UInt8(ascii: "\n") ? cr - b.startIndex : nil
}

func isOWS(_ b: UInt8) -> Bool { b == UInt8(ascii: " ") || b == UInt8(ascii: "\t") }

func trimOWS(_ b: ArraySlice<UInt8>) -> ArraySlice<UInt8> {
    var s = b
    while let f = s.first, isOWS(f) { s.removeFirst() }
    while let l = s.last, isOWS(l) { s.removeLast() }
    return s
}

/// ASCII-lowercases `a` and compares it with an already lower-case token.
func equalsLowercaseASCII(_ a: some Collection<UInt8>, _ lowercased: String) -> Bool {
    guard a.count == lowercased.utf8.count else { return false }
    for (x, y) in zip(a, lowercased.utf8) {
        if x >= 0x80 { return false }
        let norm = (x >= 0x41 && x <= 0x5A) ? x + 32 : x
        if norm != y { return false }
    }
    return true
}

func isTokenByte(_ b: UInt8) -> Bool {
    switch b {
    case UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "a")...UInt8(ascii: "z"),
        UInt8(ascii: "A")...UInt8(ascii: "Z"):
        true
    case UInt8(ascii: "!"), UInt8(ascii: "#"), UInt8(ascii: "$"), UInt8(ascii: "%"), UInt8(ascii: "&"),
        UInt8(ascii: "'"), UInt8(ascii: "*"), UInt8(ascii: "+"), UInt8(ascii: "-"), UInt8(ascii: "."),
        UInt8(ascii: "^"), UInt8(ascii: "_"), UInt8(ascii: "`"), UInt8(ascii: "|"), UInt8(ascii: "~"):
        true
    default:
        false
    }
}

/// Lower-case hexadecimal digits of `n`, as Rust's `{:x}`.
func hexDigits(_ n: Int) -> [UInt8] {
    if n == 0 { return [UInt8(ascii: "0")] }
    var out: [UInt8] = []
    var v = n
    while v > 0 {
        let d = UInt8(v & 0xF)
        out.append(d < 10 ? UInt8(ascii: "0") + d : UInt8(ascii: "a") + d - 10)
        v >>= 4
    }
    out.reverse()
    return out
}

extension Sequence<(name: HeaderName, value: HeaderValue)> {
    /// The crate's `HeaderIterExt::has`: whether any `key` header holds `token`
    /// as one of its comma-separated, case-insensitive elements.
    func has(_ key: HeaderName, _ token: String) -> Bool {
        for (name, value) in self where name == key {
            if headerValue(value, hasToken: token) { return true }
        }
        return false
    }

    func hasExpect100() -> Bool { has(.expect, "100-continue") }
}

extension HeaderMap<HeaderValue> {
    /// ``Sequence/has(_:_:)`` through the map's index, without walking every header.
    func has(_ key: HeaderName, _ token: String) -> Bool {
        for value in values(for: key) where headerValue(value, hasToken: token) { return true }
        return false
    }

    func hasExpect100() -> Bool { has(.expect, "100-continue") }
}

/// Whether `value` holds `token` as one of its comma-separated,
/// case-insensitive elements. A value holding opaque bytes (0x80 and above)
/// never matches, as `HeaderValue.string()` refuses it, like the crate's
/// `to_str().ok()`; scanning the bytes gives the same answer without
/// building a `String`.
func headerValue(_ value: HeaderValue, hasToken token: String) -> Bool {
    let bytes = value.bytes.storage
    // A HeaderValue never holds control bytes, so this is `string()`'s test.
    guard !bytes.contains(where: { $0 >= 0x80 }) else { return false }
    var start = bytes.startIndex
    while true {
        let end = bytes[start...].firstIndex(of: UInt8(ascii: ",")) ?? bytes.endIndex
        if equalsLowercaseASCII(trimOWS(ArraySlice(bytes[start..<end])), token) { return true }
        if end == bytes.endIndex { return false }
        start = end + 1
    }
}

extension StatusCode {
    /// 200 to 599.
    var isFinal: Bool { (200...599).contains(code) }

    var bodyAllowed: Bool { !isInformational && self != .noContent && self != .notModified }
}

extension Method {
    var isHTTP10: Bool { self == .get || self == .head || self == .post }

    var isHTTP11: Bool {
        self == .put || self == .delete || self == .connect || self == .options || self == .trace
            || self == .patch
    }

    var needRequestBody: Bool { self == .post || self == .put || self == .patch }

    var allowRequestBody: Bool { self != .head && self != .connect }

    func verifyVersion(_ v: Version) throws(HTTP1Error) {
        if v != .http10 && v != .http11 { throw .unsupportedVersion }
        let ok = isHTTP10 || (v == .http11 && isHTTP11)
        if !ok { throw .methodVersionMismatch(self, v) }
    }
}

/// Rust's `str::trim` for the ASCII whitespace that can occur in header values.
func trimWhitespace(_ s: Substring) -> String {
    var u = s.utf8[...]
    while let f = u.first, isASCIIWhitespace(f) { u.removeFirst() }
    while let l = u.last, isASCIIWhitespace(l) { u.removeLast() }
    return String(Substring(u))
}
