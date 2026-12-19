// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

import HTTP

/// How a message body is framed.
public enum BodyMode: Sendable, Hashable {
    /// No body.
    case noBody
    /// A `Content-Length` body. The value is the number of bytes still to read.
    case lengthDelimited(UInt64)
    /// `Transfer-Encoding: chunked`.
    case chunked
    /// The body ends when the connection closes.
    case closeDelimited
}

/// 10 KiB, 0x2800 in hex.
let defaultChunkSize = 10 * 1024
/// 4 for the hex digits of 0x2800 and 4 for the two CRLFs.
let defaultChunkOverhead = 4 + 4
let defaultChunkAndOverhead = defaultChunkSize + defaultChunkOverhead

/// Writes a body in one of the framing modes. The crate's `BodyWriter`.
struct BodyWriter: Sendable {
    enum Mode: Sendable, Equatable {
        case none
        case sized(UInt64)
        case chunked
        case closeDelimited
    }

    private(set) var mode: Mode
    private(set) var isEnded: Bool

    static func none() -> BodyWriter { BodyWriter(mode: .none, isEnded: true) }
    static func chunked() -> BodyWriter { BodyWriter(mode: .chunked, isEnded: false) }
    static func sized(_ n: UInt64) -> BodyWriter { BodyWriter(mode: .sized(n), isEnded: false) }
    static func closeDelimited() -> BodyWriter { BodyWriter(mode: .closeDelimited, isEnded: false) }

    var hasBody: Bool {
        switch mode {
        case .sized(let n): n > 0
        case .chunked, .closeDelimited: true
        case .none: false
        }
    }

    var isChunked: Bool { mode == .chunked }
    var isCloseDelimited: Bool { mode == .closeDelimited }

    var leftToSend: UInt64? {
        if case .sized(let v) = mode { return v }
        return nil
    }

    mutating func write(_ input: ArraySlice<UInt8>, _ w: inout Writer) -> Int {
        switch mode {
        case .none:
            preconditionFailure("write on a body writer without a body")
        case .sized(var left):
            let toWrite = min(w.available, input.count, Int(clamping: left))
            let ok = w.tryWrite(input.prefix(toWrite))
            precondition(ok)
            left -= UInt64(toWrite)
            mode = .sized(left)
            if left == 0 { isEnded = true }
            return toWrite
        case .chunked:
            var used = 0
            if input.isEmpty {
                if !isEnded && finish(&w) { isEnded = true }
            } else {
                // The chunk size might be smaller than the entire input, in
                // which case we continue to send chunks from the same input.
                while writeChunk(input.dropFirst(used), &used, &w, defaultChunkSize) {}
            }
            return used
        case .closeDelimited:
            if input.isEmpty {
                isEnded = true
                return 0
            }
            let toWrite = min(w.available, input.count)
            let ok = w.tryWrite(input.prefix(toWrite))
            precondition(ok)
            return toWrite
        }
    }

    private func finish(_ w: inout Writer) -> Bool {
        if isChunked {
            return w.tryWrite("0\r\n\r\n")
        }
        return true
    }

    /// The header announcing this framing.
    var bodyHeader: (HeaderName, HeaderValue) {
        switch mode {
        case .sized(let size): (.contentLength, HeaderValue(size))
        case .chunked: (.transferEncoding, HeaderValue(static: "chunked"))
        case .none, .closeDelimited: preconditionFailure("no body header for this mode")
        }
    }

    mutating func consumeDirectWrite(_ amount: Int) {
        switch mode {
        case .sized(let left):
            let rest = left - UInt64(amount)
            mode = .sized(rest)
            if rest == 0 { isEnded = true }
        case .closeDelimited:
            // There is no length to account for.
            break
        case .none, .chunked:
            preconditionFailure("direct write not possible in this mode")
        }
    }
}

/// The crate's `calculate_max_input`: how much input fits into `outputLength`
/// bytes of chunked output.
func calculateMaxInput(_ outputLength: Int) -> Int {
    let chunks = outputLength / defaultChunkAndOverhead
    let remaining = outputLength % defaultChunkAndOverhead
    let tail = max(0, remaining - defaultChunkOverhead)
    return chunks * defaultChunkSize + tail
}

/// The crate's `calculate_chunk_overhead`.
func calculateChunkOverhead(_ outputLength: Int) -> Int {
    // Hex digits of the length, plus 4 for the two CRLFs.
    var digits = 1
    var v = outputLength >> 4
    while v > 0 {
        digits += 1
        v >>= 4
    }
    return digits + 4
}

private func writeChunk(_ input: ArraySlice<UInt8>, _ used: inout Int, _ w: inout Writer, _ maxChunk: Int) -> Bool {
    // 5 is the smallest possible overhead.
    let available = max(0, w.available - 5)
    let toWrite = min(input.count, maxChunk, available)
    let hex = hexDigits(toWrite)
    let ok = w.tryWrite(size: hex.count + 2 + toWrite + 2) { buf in
        buf.append(contentsOf: hex)
        buf.append(contentsOf: [0x0D, 0x0A])
        buf.append(contentsOf: input.prefix(toWrite))
        buf.append(contentsOf: [0x0D, 0x0A])
    }
    if ok { used += toWrite }
    // Write another chunk?
    return ok && input.count > toWrite
}

/// Reads a body in one of the framing modes. The crate's `BodyReader`.
enum BodyReader: Sendable, Equatable {
    case noBody
    case lengthDelimited(UInt64)
    case chunked(Dechunker)
    case closeDelimited

    var bodyMode: BodyMode {
        switch self {
        case .noBody: .noBody
        case .lengthDelimited(let v): .lengthDelimited(v)
        case .chunked: .chunked
        case .closeDelimited: .closeDelimited
        }
    }

    var hasBody: Bool {
        switch self {
        case .noBody, .lengthDelimited(0): false
        default: true
        }
    }

    static func forRequest(
        http10: Bool,
        method: Method,
        forceRecv: Bool,
        headers: HeaderMap<HeaderValue>
    ) throws(HTTP1Error) -> BodyReader {
        // Validate framing even when the method makes us ignore the body.
        let hasTransferEncoding = headers.contains(.transferEncoding)
        if hasTransferEncoding && http10 {
            // RFC 9112 section 6.1: Transfer-Encoding in HTTP/1.0 is faulty framing.
            throw .transferEncodingInHTTP10
        }
        // RFC 9112 section 6.3: both headers may be an attempt at request
        // smuggling. Reject instead of picking one framing.
        if hasTransferEncoding && headers.contains(.contentLength) {
            throw .conflictingBodyHeaders
        }
        let chunked = try requestTransferEncoding(headers)
        let contentLength = try parseContentLength(headers.values(for: .contentLength))
        if !method.allowRequestBody && !forceRecv {
            return .noBody
        }
        if chunked { return .chunked(.size) }
        if let len = contentLength { return .lengthDelimited(len) }
        // RFC 9112 section 6.3: unframed requests have a zero-length body.
        return .noBody
    }

    static func forResponse(
        http10: Bool,
        method: Method,
        statusCode: UInt16,
        forceRecv: Bool,
        headers: HeaderMap<HeaderValue>
    ) throws(HTTP1Error) -> BodyReader {
        let headerDefined = try headerDefined(http10: http10, headers: headers) ?? .closeDelimited
        // Is body mode being defined in headers?
        let bodyModeDefined = headerDefined.bodyMode != .closeDelimited
        // Are we allowed to receive a body?
        let bodyAllowed = responseBodyAllowed(method, statusCode)
        if bodyModeDefined && (bodyAllowed || forceRecv) {
            // Response contains a body header (even Content-Length: 0) and
            // expects a body or is forcing a body.
            return headerDefined
        } else if !bodyModeDefined && bodyAllowed {
            // No body header, but a body might follow: close delimited.
            return headerDefined
        } else {
            return .noBody
        }
    }

    private static func headerDefined(http10: Bool, headers: HeaderMap<HeaderValue>) throws(HTTP1Error) -> BodyReader? {
        let contentLength = try parseContentLength(headers.values(for: .contentLength))
        let chunked = headers.has(.transferEncoding, "chunked")
        if chunked && !http10 {
            // RFC 2616 section 4.4: with a non-identity transfer-coding,
            // Content-Length MUST be ignored.
            return .chunked(.size)
        }
        if let len = contentLength { return .lengthDelimited(len) }
        return nil
    }

    mutating func read(
        _ src: ArraySlice<UInt8>,
        into dst: inout [UInt8],
        maxBytes: Int,
        stopOnChunkBoundary: Bool,
        maxSizeLine: Int
    ) throws(HTTP1Error) -> (Int, Int) {
        switch self {
        case .lengthDelimited(let left):
            let toRead = min(src.count, maxBytes, Int(clamping: left))
            dst.append(contentsOf: src.prefix(toRead))
            self = .lengthDelimited(left - UInt64(toRead))
            return (toRead, toRead)
        case .chunked(var dechunker):
            defer { self = .chunked(dechunker) }
            var inputUsed = 0
            var outputUsed = 0
            while true {
                let (i, o) = try dechunker.parseInput(
                    src.dropFirst(inputUsed), into: &dst, maxOut: maxBytes - outputUsed, maxSizeLine: maxSizeLine)
                inputUsed += i
                outputUsed += o
                if i == 0 || inputUsed == src.count || outputUsed == maxBytes { break }
                if dechunker.isEnded { break }
                if stopOnChunkBoundary && dechunker.isOnChunkBoundary { break }
            }
            return (inputUsed, outputUsed)
        case .noBody:
            return (0, 0)
        case .closeDelimited:
            let toRead = min(src.count, maxBytes)
            dst.append(contentsOf: src.prefix(toRead))
            return (toRead, toRead)
        }
    }

    var isEnded: Bool {
        switch self {
        case .noBody: true
        case .lengthDelimited(let v): v == 0
        case .chunked(let d): d.isEnded
        case .closeDelimited: false
        }
    }

    var isEndedChunked: Bool {
        if case .chunked(let d) = self { return d.isEnding || d.isEnded }
        return false
    }

    var isOnChunkBoundary: Bool {
        if case .chunked(let d) = self { return d.isOnChunkBoundary }
        return false
    }
}

/// Whether a response to `method` with `statusCode` may carry a body.
func responseBodyAllowed(_ method: Method, _ statusCode: UInt16) -> Bool {
    let isSuccess = (200...299).contains(statusCode)
    let isInformational = (100...199).contains(statusCode)
    // RFC 2616 section 4.3: responses to HEAD, 1xx, 204 and 304 have no body.
    // A client MUST ignore framing headers in a successful response to CONNECT.
    let notAllowed =
        method == .head || (isSuccess && method == .connect) || isInformational || statusCode == 204
        || statusCode == 304
    return !notAllowed
}

/// Parses all `Content-Length` values. Equal duplicates (also in a comma list)
/// collapse into one; differing values are an error.
func parseContentLength(_ values: [HeaderValue]) throws(HTTP1Error) -> UInt64? {
    var result: UInt64?
    for value in values {
        let bytes = Array(value.bytes)
        for element in bytes.split(separator: UInt8(ascii: ","), omittingEmptySubsequences: false) {
            let n = try parseContentLengthValue(element)
            if let prev = result, prev != n { throw .tooManyContentLengthHeaders }
            result = n
        }
    }
    return result
}

/// One `Content-Length` value: `1*DIGIT` with optional surrounding whitespace.
func parseContentLengthValue(_ value: some Collection<UInt8>) throws(HTTP1Error) -> UInt64 {
    let trimmed = trimOWS(ArraySlice(value))
    if trimmed.isEmpty { throw .badContentLengthHeader }
    var n: UInt64 = 0
    for b in trimmed {
        guard b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9") else { throw .badContentLengthHeader }
        let (m, o1) = n.multipliedReportingOverflow(by: 10)
        let (s, o2) = m.addingReportingOverflow(UInt64(b - UInt8(ascii: "0")))
        if o1 || o2 { throw .badContentLengthHeader }
        n = s
    }
    return n
}

/// Validates a request's `Transfer-Encoding` and returns whether it is chunked.
private func requestTransferEncoding(_ headers: HeaderMap<HeaderValue>) throws(HTTP1Error) -> Bool {
    var chunked = false
    var unsupported = false
    let values = headers.values(for: .transferEncoding)
    for value in values {
        var remaining = ArraySlice(Array(value.bytes))
        while !remaining.isEmpty {
            let (element, rest) = try nextTransferElement(remaining)
            remaining = rest
            let trimmed = trimOWS(element)
            if trimmed.isEmpty { continue }
            if chunked {
                // chunked was not the final coding.
                throw .badTransferEncodingHeader
            }
            if try transferElementIsChunked(trimmed) {
                chunked = true
                continue
            }
            unsupported = true
        }
    }
    // A header without any coding is as ambiguous as one not ending in chunked.
    if !values.isEmpty && !chunked { throw .badTransferEncodingHeader }
    if unsupported { throw .unsupportedTransferCoding }
    return chunked
}

private func nextTransferElement(_ bytes: ArraySlice<UInt8>) throws(HTTP1Error) -> (ArraySlice<UInt8>, ArraySlice<UInt8>) {
    var quoted = false
    var escaped = false
    for i in bytes.indices {
        let b = bytes[i]
        if escaped {
            escaped = false
            continue
        }
        if quoted && b == UInt8(ascii: "\\") {
            escaped = true
            continue
        }
        if b == UInt8(ascii: "\"") {
            quoted.toggle()
            continue
        }
        if b == UInt8(ascii: ",") && !quoted {
            return (bytes[bytes.startIndex..<i], bytes[(i + 1)...])
        }
    }
    if quoted { throw .badTransferEncodingHeader }
    return (bytes, [])
}

private func transferElementIsChunked(_ element: ArraySlice<UInt8>) throws(HTTP1Error) -> Bool {
    let nameLen = element.prefix(while: isTokenByte).count
    if nameLen == 0 { throw .badTransferEncodingHeader }
    let name = element.prefix(nameLen)
    let params = element.dropFirst(nameLen)
    if equalsLowercaseASCII(name, "chunked") {
        if !trimOWS(params).isEmpty { throw .badTransferEncodingHeader }
        return true
    }
    if !validTransferParameters(params) { throw .badTransferEncodingHeader }
    return false
}

private func validTransferParameters(_ input: ArraySlice<UInt8>) -> Bool {
    var params = input
    while true {
        params = trimOWS(params)
        if params.isEmpty { return true }
        guard params.first == UInt8(ascii: ";") else { return false }
        params = trimOWS(params.dropFirst())
        var len = params.prefix(while: isTokenByte).count
        if len == 0 { return false }
        params = trimOWS(params.dropFirst(len))
        guard params.first == UInt8(ascii: "=") else { return false }
        params = trimOWS(params.dropFirst())
        if params.first == UInt8(ascii: "\"") {
            guard let rest = afterQuotedString(params.dropFirst()) else { return false }
            params = rest
            continue
        }
        len = params.prefix(while: isTokenByte).count
        if len == 0 { return false }
        params = params.dropFirst(len)
    }
}

private func afterQuotedString(_ bytes: ArraySlice<UInt8>) -> ArraySlice<UInt8>? {
    var escaped = false
    for i in bytes.indices {
        let b = bytes[i]
        if escaped {
            if !(b == 0x09 || b == 0x20 || (0x21...0x7E).contains(b) || b >= 0x80) { return nil }
            escaped = false
            continue
        }
        if b == UInt8(ascii: "\\") {
            escaped = true
            continue
        }
        if b == UInt8(ascii: "\"") { return bytes[(i + 1)...] }
        if !(b == 0x09 || b == 0x20 || b == 0x21 || (0x23...0x5B).contains(b) || (0x5D...0x7E).contains(b) || b >= 0x80) {
            return nil
        }
    }
    return nil
}
