// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

import HTTP

/// The single error type thrown by every `HTTP1` entry point.
///
/// The cases follow `ureq-proto`'s `Error` enum, renamed to Swift style.
/// ``headTooLarge`` is new in this port (RFC-0048 D6), and ``tooManyHeaders``
/// is the crate's `HttpParseTooManyHeaders`. The enum is not frozen: new cases
/// may be added in a minor release.
public enum HTTP1Error: Error, Sendable, Equatable, CustomStringConvertible {
    /// A header name or value could not be built.
    case badHeader(String)
    /// The HTTP version is not HTTP/1.0 or HTTP/1.1.
    case unsupportedVersion
    /// The method is not valid for the HTTP version, such as `TRACE` in HTTP/1.0.
    case methodVersionMismatch(Method, Version)
    /// More than one `Host` header.
    case tooManyHostHeaders
    /// `Content-Length` headers disagree, or more than one was sent.
    case tooManyContentLengthHeaders
    /// The `Host` header is not a string.
    case badHostHeader
    /// The `Authorization` header is not a string.
    case badAuthorizationHeader
    /// The `Content-Length` header is not a plain decimal number.
    case badContentLengthHeader
    /// A message has both `Transfer-Encoding` and `Content-Length`.
    case conflictingBodyHeaders
    /// A request `Transfer-Encoding` is malformed or does not end in `chunked`.
    case badTransferEncodingHeader
    /// An HTTP/1.0 request carries `Transfer-Encoding`.
    case transferEncodingInHTTP10
    /// A request `Transfer-Encoding` has a coding other than `chunked`.
    case unsupportedTransferCoding
    /// The output limit is too small to write anything.
    case outputOverflow
    /// A chunk length is not ASCII.
    case chunkLenNotASCII
    /// A chunk length is not a hexadecimal number.
    case chunkLenNotANumber
    /// A chunk was not followed by CRLF, or its size line was too long.
    case chunkExpectedCrLf
    /// Body bytes were written after the body was finished.
    case bodyContentAfterFinish
    /// More body bytes were written than `Content-Length` allows.
    case bodyLargerThanContentLength
    /// The method or status does not allow a body.
    case bodyNotAllowed
    /// The message head could not be parsed.
    case httpParseFail(String)
    /// The message head has more headers than the configured limit.
    case tooManyHeaders
    /// A redirect response has no `Location` header.
    case noLocationHeader
    /// A redirect `Location` header is malformed.
    case badLocationHeader(String)
    /// A `100 Continue` response carried headers.
    case headersWith100
    /// The body is chunked, so a direct read or write is not possible.
    case bodyIsChunked
    /// An `Expect: 100-continue` request was rejected with a non-final status.
    case badReject100Status(StatusCode)
    /// The message head is larger than the configured `maxHeadBytes`.
    /// A server should answer `431 Request Header Fields Too Large`.
    case headTooLarge

    public var description: String {
        switch self {
        case .badHeader(let v): "bad header: \(v)"
        case .unsupportedVersion: "unsupported http version"
        case .methodVersionMismatch(let m, let v): "\(m) not valid for HTTP version \(v)"
        case .tooManyHostHeaders: "more than one host header"
        case .tooManyContentLengthHeaders: "conflicting content-length headers"
        case .badHostHeader: "host header is not a string"
        case .badAuthorizationHeader: "authorization header is not a string"
        case .badContentLengthHeader: "content-length header not a number"
        case .conflictingBodyHeaders: "both transfer-encoding and content-length headers"
        case .badTransferEncodingHeader: "invalid request transfer-encoding; final coding must be chunked"
        case .transferEncodingInHTTP10: "HTTP/1.0 request contains transfer-encoding"
        case .unsupportedTransferCoding: "request transfer-encoding has a coding other than chunked"
        case .outputOverflow: "output too small to write output"
        case .chunkLenNotASCII: "chunk length is not ascii"
        case .chunkLenNotANumber: "chunk length cannot be read as a number"
        case .chunkExpectedCrLf: "chunk expected crlf as next character"
        case .bodyContentAfterFinish: "attempt to stream body after sending finish (&[])"
        case .bodyLargerThanContentLength: "attempt to write larger body than content-length"
        case .bodyNotAllowed: "body not allowed by method"
        case .httpParseFail(let v): "http parse fail: \(v)"
        case .tooManyHeaders: "http parse resulted in too many headers"
        case .noLocationHeader: "missing a location header"
        case .badLocationHeader(let v): "location header is malformed: \(v)"
        case .headersWith100: "received headers with 100-continue response"
        case .bodyIsChunked: "body is chunked"
        case .badReject100Status(let v): "expect-100 must be rejected with a final status: \(v)"
        case .headTooLarge: "message head is larger than the configured limit"
        }
    }
}
