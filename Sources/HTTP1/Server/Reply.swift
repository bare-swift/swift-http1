// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

import HTTP

/// Limits for the server side (RFC-0048 D6).
public struct ServerConfig: Sendable, Hashable {
    /// The most header fields a request head may have. The crate's `MAX_REQUEST_HEADERS`.
    public var maxHeaders: Int
    /// The largest request head, in bytes. Past it, ``Reply/tryRequest(_:)``
    /// throws ``HTTP1Error/headTooLarge`` and the server should answer 431.
    public var maxHeadBytes: Int
    /// The longest chunk-size line accepted in a chunked request body.
    public var maxChunkSizeLineBytes: Int

    /// The defaults: 128 headers, a 64 KiB head and the crate's 20-byte chunk-size line.
    public init(maxHeaders: Int = 128, maxHeadBytes: Int = 64 * 1024, maxChunkSizeLineBytes: Int = 20) {
        self.maxHeaders = maxHeaders
        self.maxHeadBytes = maxHeadBytes
        self.maxChunkSizeLineBytes = maxChunkSizeLineBytes
    }
}

/// The states of a ``Reply``. Each is a marker type with no values.
public enum ReplyState {
    /// Waiting for the request head.
    public enum RecvRequest {}
    /// The client sent `Expect: 100-continue`: accept or reject it.
    public enum Send100 {}
    /// Reading the request body.
    public enum RecvBody {}
    /// Waiting for the caller's response head.
    public enum ProvideResponse {}
    /// Writing the response head.
    public enum SendResponse {}
    /// Writing the response body.
    public enum SendBody {}
    /// The exchange is over: decide whether to keep the connection.
    public enum Cleanup {}
}

enum ResponsePhase: Sendable, Equatable {
    case status
    case headers(Int)
    case body

    var isPrelude: Bool { self != .body }
}

struct BodyState: Sendable {
    var reader: BodyReader?
    var writer: BodyWriter?
    var stopOnChunkBoundary = false
}

struct ReplyInner: Sendable {
    var config: ServerConfig
    var phase: ResponsePhase = .status
    var state = BodyState()
    var response: AmendedResponse?
    var closeReason = CloseReasons()
    var forceRecvBody = false
    var forceSendBody = false
    var method: Method?
    var http10 = false
    var expect100 = false
    var expect100Reject = false
}

/// A server-side HTTP/1.1 exchange: one request in, one response out.
///
/// `Reply` is the port of `ureq-proto`'s `server::Reply`. Each state is a
/// separate type, and moving to the next state consumes the current value, so
/// the compiler rejects out-of-order calls such as sending a response before
/// the request head is read.
///
/// ```swift
/// var reply = Reply()
/// guard let request = try reply.tryRequest(input[...]).request else { /* read more */ }
/// switch reply.proceed() { ... }
/// ```
///
/// No method performs I/O. Input is an `ArraySlice<UInt8>`, and every read
/// reports how many bytes it consumed. Output is appended to an `[UInt8]` and
/// never grows it by more than `maxBytes`.
public struct Reply<State>: ~Copyable {
    var inner: ReplyInner

    init(_ inner: ReplyInner) { self.inner = inner }
}

/// The states that can follow ``ReplyState/RecvRequest``.
public enum RecvRequestResult: ~Copyable {
    /// The client expects `100 Continue` before sending its body.
    case send100(Reply<ReplyState.Send100>)
    /// The request has a body to read.
    case recvBody(Reply<ReplyState.RecvBody>)
    /// The request has no body.
    case provideResponse(Reply<ReplyState.ProvideResponse>)
}

/// The states that can follow ``ReplyState/SendResponse``.
public enum SendResponseResult: ~Copyable {
    /// The response has a body to write.
    case sendBody(Reply<ReplyState.SendBody>)
    /// The response has no body.
    case cleanup(Reply<ReplyState.Cleanup>)
}

extension ReplyInner {
    mutating func recordCloseReason(_ reason: CloseReason) {
        closeReason.record(reason)
    }
}

// MARK: - RecvRequest

extension Reply where State == ReplyState.RecvRequest {
    /// Starts an exchange, waiting for a request head.
    public init(config: ServerConfig = ServerConfig()) {
        self.init(ReplyInner(config: config))
    }

    /// Tries to read a request head from `input`.
    ///
    /// Returns `(0, nil)` until `input` holds the complete head, so the caller
    /// should keep the bytes and call again with more. Once complete, it
    /// returns the bytes the head used and the head itself.
    public mutating func tryRequest(_ input: ArraySlice<UInt8>) throws(HTTP1Error) -> (consumed: Int, request: RequestHead?) {
        guard let (used, request) = try doTryRequest(input) else { return (0, nil) }

        inner.method = request.method
        inner.expect100 = request.headers.hasExpect100()

        let isHTTP10 = request.version == .http10
        let isKeepAlive = request.headers.has(.connection, "keep-alive")
        let isConnClose = request.headers.has(.connection, "close")

        inner.http10 = isHTTP10
        if isHTTP10 && !isKeepAlive {
            inner.recordCloseReason(.closeDelimitedBody)
        }
        if isConnClose {
            inner.recordCloseReason(.clientConnectionClose)
        }
        return (used, request)
    }

    private mutating func doTryRequest(_ input: ArraySlice<UInt8>) throws(HTTP1Error) -> (Int, RequestHead)? {
        guard
            let (used, request) = try HTTP1Parser.tryParseRequest(
                input, maxHeaders: inner.config.maxHeaders, maxHeadBytes: inner.config.maxHeadBytes)
        else { return nil }
        let reader = try BodyReader.forRequest(
            http10: request.version == .http10,
            method: request.method,
            forceRecv: inner.forceRecvBody,
            headers: request.headers)
        inner.state.reader = reader
        return (used, request)
    }

    /// Whether a request head has been read.
    public var canProceed: Bool { inner.state.reader != nil }

    /// Moves on once the request head is read. Returns `nil` (and ends the
    /// exchange) if ``canProceed`` is false.
    public consuming func proceed() -> RecvRequestResult? {
        guard let reader = inner.state.reader else { return nil }
        if reader.hasBody {
            if inner.expect100 {
                return .send100(Reply<ReplyState.Send100>(inner))
            }
            return .recvBody(Reply<ReplyState.RecvBody>(inner))
        }
        return .provideResponse(Reply<ReplyState.ProvideResponse>(inner))
    }

    /// Reads a request body even where the method does not allow one, such as
    /// `CONNECT`. Call before ``tryRequest(_:)``.
    public mutating func forceRecvBody() {
        inner.forceRecvBody = true
    }
}

// MARK: - Send100

extension Reply where State == ReplyState.Send100 {
    /// Writes `HTTP/1.1 100 Continue` and moves on to reading the body.
    public consuming func accept(into output: inout [UInt8], maxBytes: Int = .max) throws(HTTP1Error) -> Reply<ReplyState.RecvBody> {
        let ok = withWriter(&output, maxBytes: maxBytes) { w in
            writeStatusLine((.http11, .continue), &w, endHead: true)
        }
        if !ok { throw .outputOverflow }
        return Reply<ReplyState.RecvBody>(inner)
    }

    /// Declines the body. The response must then have a final status (200–599).
    public consuming func reject() -> Reply<ReplyState.ProvideResponse> {
        inner.expect100Reject = true
        return Reply<ReplyState.ProvideResponse>(inner)
    }
}

func writeStatusLine(_ line: (Version, StatusCode), _ w: inout Writer, endHead: Bool) -> Bool {
    let text = "\(line.0) \(line.1.code) \(line.1.canonicalReason ?? "Unknown")\r\n\(endHead ? "\r\n" : "")"
    return w.tryWrite(text)
}

// MARK: - RecvBody

extension Reply where State == ReplyState.RecvBody {
    /// Decodes body bytes from `input` into `output`, appending at most `maxBytes`.
    /// Returns the input consumed and the output produced.
    public mutating func read(
        _ input: ArraySlice<UInt8>,
        into output: inout [UInt8],
        maxBytes: Int = .max
    ) throws(HTTP1Error) -> (consumed: Int, produced: Int) {
        guard var reader = inner.state.reader else { return (0, 0) }
        if reader.isEnded { return (0, 0) }
        defer { inner.state.reader = reader }
        return try reader.read(
            input, into: &output, maxBytes: maxBytes,
            stopOnChunkBoundary: inner.state.stopOnChunkBoundary,
            maxSizeLine: inner.config.maxChunkSizeLineBytes)
    }

    /// Accounts for `amount` body bytes the caller read straight from the
    /// connection. Only for `Content-Length` bodies.
    public mutating func consumeDirectRead(_ amount: Int) throws(HTTP1Error) {
        guard case .lengthDelimited(let left) = inner.state.reader else { throw .bodyIsChunked }
        if UInt64(amount) > left { throw .bodyLargerThanContentLength }
        inner.state.reader = .lengthDelimited(left - UInt64(amount))
    }

    /// Body bytes still to read, for a `Content-Length` body.
    public var remaining: UInt64? {
        if case .lengthDelimited(let left) = inner.state.reader { return left }
        return nil
    }

    /// Makes ``read(_:into:maxBytes:)`` stop at the end of each chunk.
    public mutating func stopOnChunkBoundary(_ enabled: Bool) {
        inner.state.stopOnChunkBoundary = enabled
    }

    /// Whether the reader is between two chunks.
    public var isOnChunkBoundary: Bool { inner.state.reader?.isOnChunkBoundary ?? false }

    /// How the request body is framed.
    public var bodyMode: BodyMode { inner.state.reader?.bodyMode ?? .noBody }

    /// Whether the whole body has been read.
    public var isEnded: Bool { inner.state.reader?.isEnded ?? true }

    /// Moves on to the response. The body must be fully read.
    public consuming func proceed() -> Reply<ReplyState.ProvideResponse> {
        precondition(isEnded, "proceed() before the request body was fully read")
        return Reply<ReplyState.ProvideResponse>(inner)
    }

    /// Moves on to the response without reading the rest of the body. The
    /// connection will be closed afterwards.
    public consuming func abandon() -> Reply<ReplyState.ProvideResponse> {
        if !isEnded {
            inner.recordCloseReason(.unreadRequestBody)
        }
        return Reply<ReplyState.ProvideResponse>(inner)
    }
}

// MARK: - ProvideResponse

extension Reply where State == ReplyState.ProvideResponse {
    /// Supplies the response head.
    ///
    /// The state machine adds `transfer-encoding: chunked` when no framing
    /// header is set and the response has a body, adjusts the head for HTTP/1.0
    /// clients, and rejects framing headers the method or status forbids.
    public consuming func provide(_ response: ResponseHead) throws(HTTP1Error) -> Reply<ReplyState.SendResponse> {
        if inner.expect100Reject && !response.status.isFinal {
            throw .badReject100Status(response.status)
        }
        var inner = appendRequest(inner, response)
        var amended = inner.response!

        if amended.headers.has(.connection, "close") {
            inner.recordCloseReason(.serverConnectionClose)
        }

        let writer = inner.state.writer!
        inner.state.writer = nil
        let info = try amended.analyze(writer)
        let bodyProvided = info.bodyMode.hasBody
        let status = amended.prelude.1.code
        let method = inner.method!
        let bodyAllowed = responseBodyAllowed(method, status)
        let forceSend = inner.forceSendBody
        let shouldSendBody = bodyAllowed || forceSend

        // HEAD and 304 may describe the selected representation without sending it.
        // 1xx and 204 keep rejecting body headers.
        let metadataOnly = status == 304 || (method == .head && status >= 200 && status != 204)

        if bodyProvided && !shouldSendBody && !metadataOnly {
            // A body header was set but the method does not allow a body.
            throw .bodyNotAllowed
        }

        var bodyMode = info.bodyMode
        if inner.http10 {
            // Chunked coding is HTTP/1.1 only (RFC 9112 section 7.1). An
            // HTTP/1.0 client reads the body until the connection closes, and a
            // Transfer-Encoding header means nothing to it.
            for (name, value) in amended.headers where name == .transferEncoding {
                guard let text = try? value.string() else {
                    throw .badHeader("unsupported response transfer-encoding")
                }
                let onlyChunked = text.split(separator: ",", omittingEmptySubsequences: false).allSatisfy {
                    equalsLowercaseASCII(trimWhitespace($0).utf8, "chunked")
                }
                if !onlyChunked { throw .badHeader("unsupported response transfer-encoding") }
            }
            amended.removeTransferEncoding()
            if bodyMode.isChunked {
                bodyMode = .closeDelimited()
            }
        }

        if bodyProvided && !info.resBodyHeader && shouldSendBody && !bodyMode.isCloseDelimited {
            // No body header was set: set one.
            let header = bodyMode.bodyHeader
            amended.setHeader(header.0, header.1)
        }

        let finalWriter = metadataOnly && !forceSend ? BodyWriter.none() : bodyMode

        let responseKeepAlive = amended.headers.has(.connection, "keep-alive")

        if finalWriter.isCloseDelimited {
            inner.recordCloseReason(.closeDelimitedBody)
        }

        if inner.http10 && !inner.closeReason.isEmpty && responseKeepAlive {
            amended.removeKeepAlive()
        }

        // An HTTP/1.0 client assumes the server closes unless told otherwise
        // (RFC 9112 Appendix C.2.2). Any recorded close reason means we do close.
        if inner.http10 && inner.closeReason.isEmpty && !responseKeepAlive {
            amended.setHeader(.connection, HeaderValue(static: "keep-alive"))
        }

        inner.response = amended
        inner.state.writer = finalWriter
        return Reply<ReplyState.SendResponse>(inner)
    }

    /// Sends a response body even where the method or status forbids one,
    /// such as a `HEAD` response with `content-length`.
    public mutating func forceSendBody() {
        inner.forceSendBody = true
    }
}

private func appendRequest(_ inner: ReplyInner, _ response: ResponseHead) -> ReplyInner {
    var inner = inner
    var response = response
    // An HTTP/1.0 client is answered in HTTP/1.0, whatever version the
    // response was built with.
    if inner.http10 {
        response.version = .http10
    }
    let methodAllowsBody = inner.method!.allowRequestBody
    let statusAllowsBody = response.status.bodyAllowed
    inner.state.writer = methodAllowsBody && statusAllowsBody ? .chunked() : BodyWriter.none()
    inner.response = AmendedResponse(response)
    return inner
}

// MARK: - SendResponse

extension Reply where State == ReplyState.SendResponse {
    /// Writes as much of the response head as fits in `maxBytes`. Call until
    /// ``isFinished``. Returns the bytes written.
    public mutating func write(into output: inout [UInt8], maxBytes: Int = .max) throws(HTTP1Error) -> Int {
        let response = inner.response!
        var phase = inner.phase
        defer { inner.phase = phase }
        return try withWriter(&output, maxBytes: maxBytes) { (w) throws(HTTP1Error) in
            try writePrelude(response, &phase, &w)
            return w.count
        }
    }

    /// Whether the whole response head has been written.
    public var isFinished: Bool { !inner.phase.isPrelude }

    /// Moves on to the body, or to cleanup when there is none.
    public consuming func proceed() -> SendResponseResult {
        precondition(isFinished, "proceed() before the response head was written")
        if let writer = inner.state.writer, writer.hasBody {
            return .sendBody(Reply<ReplyState.SendBody>(inner))
        }
        return .cleanup(Reply<ReplyState.Cleanup>(inner))
    }
}

private func writePrelude(_ response: AmendedResponse, _ phase: inout ResponsePhase, _ w: inout Writer) throws(HTTP1Error) {
    let atStart = w.count
    while writePreludePart(response, &phase, &w) {}
    let written = w.count - atStart
    if written > 0 || phase == .body { return }
    throw .outputOverflow
}

private func writePreludePart(_ response: AmendedResponse, _ phase: inout ResponsePhase, _ w: inout Writer) -> Bool {
    switch phase {
    case .status:
        let ok = writeStatusLine(response.prelude, &w, endHead: false)
        if ok { phase = .headers(0) }
        return ok
    case .headers(var index):
        let all = response.headers
        while index < all.count {
            let (name, value) = all[index]
            let ok = w.tryWrite(size: name.rawValue.utf8.count + 2 + value.count + 2) { buf in
                buf.append(contentsOf: name.rawValue.utf8)
                buf.append(contentsOf: [UInt8(ascii: ":"), UInt8(ascii: " ")])
                buf.append(contentsOf: value.bytes)
                buf.append(contentsOf: [0x0D, 0x0A])
            }
            if !ok { break }
            index += 1
        }
        phase = .headers(index)
        if index == all.count && w.tryWrite([0x0D, 0x0A]) {
            phase = .body
        }
        return false
    case .body:
        return false
    }
}

// MARK: - SendBody

extension Reply where State == ReplyState.SendBody {
    /// Encodes body bytes from `input` into `output`, appending at most `maxBytes`.
    /// Pass an empty `input` to finish the body. Returns the input consumed
    /// and the output produced.
    public mutating func write(
        _ input: ArraySlice<UInt8>,
        into output: inout [UInt8],
        maxBytes: Int = .max
    ) throws(HTTP1Error) -> (consumed: Int, produced: Int) {
        var writer = inner.state.writer!
        if !input.isEmpty && writer.isEnded { throw .bodyContentAfterFinish }
        if let left = writer.leftToSend, UInt64(input.count) > left {
            throw .bodyLargerThanContentLength
        }
        defer { inner.state.writer = writer }
        return withWriter(&output, maxBytes: maxBytes) { w in
            let used = writer.write(input, &w)
            return (used, w.count)
        }
    }

    /// Accounts for `amount` body bytes the caller wrote straight to the
    /// connection. Not possible for a chunked body.
    public mutating func consumeDirectWrite(_ amount: Int) throws(HTTP1Error) {
        var writer = inner.state.writer!
        if writer.isChunked { throw .bodyIsChunked }
        if amount > 0 && writer.isCloseDelimited && writer.isEnded { throw .bodyContentAfterFinish }
        if let left = writer.leftToSend, UInt64(amount) > left { throw .bodyLargerThanContentLength }
        writer.consumeDirectWrite(amount)
        inner.state.writer = writer
    }

    /// How much input fits in `outputLength` bytes of output.
    public func calculateMaxInput(_ outputLength: Int) -> Int {
        // For non-chunked, the entire output can be used.
        if !isChunked { return outputLength }
        return HTTP1.calculateMaxInput(outputLength)
    }

    /// Whether the body is sent chunked.
    public var isChunked: Bool { inner.state.writer!.isChunked }

    /// Whether the whole body has been written.
    public var isFinished: Bool { inner.state.writer!.isEnded }

    /// Moves on to cleanup. The body must be finished.
    public consuming func proceed() -> Reply<ReplyState.Cleanup> {
        precondition(isFinished, "proceed() before the response body was finished")
        return Reply<ReplyState.Cleanup>(inner)
    }
}

// MARK: - Cleanup

extension Reply where State == ReplyState.Cleanup {
    /// Whether the connection must be closed rather than reused.
    public var mustCloseConnection: Bool { closeReason != nil }

    /// The first recorded reason to close the connection, if any.
    public var closeReason: CloseReason? { inner.closeReason.first }
}
