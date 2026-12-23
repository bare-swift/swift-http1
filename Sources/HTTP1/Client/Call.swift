// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

import Base64
import HTTP

/// Limits for the client side (RFC-0048 D6).
public struct ClientConfig: Sendable, Hashable {
    /// The most header fields a response head may have. The crate's `MAX_RESPONSE_HEADERS`.
    public var maxHeaders: Int
    /// The largest response head, in bytes.
    public var maxHeadBytes: Int
    /// The longest chunk-size line accepted in a chunked response body.
    public var maxChunkSizeLineBytes: Int

    /// The defaults: 128 headers, a 64 KiB head and the crate's 20-byte chunk-size line.
    public init(maxHeaders: Int = 128, maxHeadBytes: Int = 64 * 1024, maxChunkSizeLineBytes: Int = 20) {
        self.maxHeaders = maxHeaders
        self.maxHeadBytes = maxHeadBytes
        self.maxChunkSizeLineBytes = maxChunkSizeLineBytes
    }
}

/// The states of a ``Call``. Each is a marker type with no values.
public enum CallState {
    /// The request can still be amended.
    public enum Prepare {}
    /// Writing the request head.
    public enum SendRequest {}
    /// Waiting for `100 Continue` before sending the body.
    public enum Await100 {}
    /// Writing the request body.
    public enum SendBody {}
    /// Waiting for the response head.
    public enum RecvResponse {}
    /// Reading the response body.
    public enum RecvBody {}
    /// The response is a redirect.
    public enum Redirect {}
    /// The exchange is over: decide whether to keep the connection.
    public enum Cleanup {}
}

/// How authorization headers survive a redirect.
public enum RedirectAuthHeaders: Sendable, Hashable {
    /// Never keep them.
    case never
    /// Keep them when the host stays the same and the scheme stays the same
    /// or moves to `https`.
    case sameHost
}

enum RequestPhase: Sendable, Equatable {
    case line
    case headers(Int)
    case body

    var isPrelude: Bool { self != .body }
}

struct CallBodyState: Sendable {
    var phase: RequestPhase = .line
    var writer: BodyWriter = .none()
    var reader: BodyReader?
    var allowNonStandardMethods = false
    var absoluteForm = false
    var stopOnChunkBoundary = false

    var needResponseBody: Bool {
        switch reader {
        case .noBody?, .lengthDelimited(0)?: false
        default: true
        }
    }
}

struct CallInner: Sendable {
    var config: ClientConfig
    var request: AmendedRequest
    var analyzed = false
    var state = CallBodyState()
    var closeReason: [CloseReason] = []
    var forceRecvBody = false
    var forceSendBody = false
    var await100Continue = false
    var status: StatusCode?
    var location: HeaderValue?

    var isRedirect: Bool {
        // 304 is a redirect code, but it has no location and is not followed.
        guard let s = status else { return false }
        return s.isRedirection && s != .notModified
    }
}

/// A client-side HTTP/1.1 exchange: one request out, one response in.
///
/// `Call` is the port of `ureq-proto`'s `client::Call`. Like ``Reply``, each
/// state is a separate type and every transition consumes the current value.
/// No method performs I/O.
public struct Call<State>: ~Copyable {
    var inner: CallInner

    init(_ inner: CallInner) { self.inner = inner }
}

/// The states that can follow ``CallState/SendRequest``.
public enum SendRequestResult: ~Copyable {
    /// The request sent `Expect: 100-continue`.
    case await100(Call<CallState.Await100>)
    /// The request has a body to send.
    case sendBody(Call<CallState.SendBody>)
    /// The request has no body.
    case recvResponse(Call<CallState.RecvResponse>)
}

/// The states that can follow ``CallState/Await100``.
public enum Await100Result: ~Copyable {
    /// Send the body.
    case sendBody(Call<CallState.SendBody>)
    /// The server answered with a final response: do not send the body.
    case recvResponse(Call<CallState.RecvResponse>)
}

/// The states that can follow ``CallState/RecvResponse``.
public enum RecvResponseResult: ~Copyable {
    /// The response has a body.
    case recvBody(Call<CallState.RecvBody>)
    /// A redirect without a body.
    case redirect(Call<CallState.Redirect>)
    /// A response without a body.
    case cleanup(Call<CallState.Cleanup>)
}

/// The states that can follow ``CallState/RecvBody``.
public enum RecvBodyResult: ~Copyable {
    /// The response was a redirect.
    case redirect(Call<CallState.Redirect>)
    /// The exchange is over.
    case cleanup(Call<CallState.Cleanup>)
}

// MARK: - Prepare

extension Call where State == CallState.Prepare {
    /// Starts an exchange for `request`.
    public init(request: RequestHead, headerCasing: HeaderCasing = HeaderCasing(), config: ClientConfig = ClientConfig()) {
        var closeReason: [CloseReason] = []
        if request.version == .http10 {
            closeReason.append(.closeDelimitedBody)
        }
        if request.headers.has(.connection, "close") {
            closeReason.append(.clientConnectionClose)
        }
        var inner = CallInner(config: config, request: AmendedRequest(request, casing: headerCasing))
        inner.closeReason = closeReason
        inner.await100Continue = request.headers.hasExpect100()
        inner.state.writer = request.method.needRequestBody ? .chunked() : .none()
        self.init(inner)
    }

    /// The request method.
    public var method: Method { inner.request.method }
    /// The request URI.
    public var uri: URI { inner.request.uri }
    /// The request version.
    public var version: Version { inner.request.version }
    /// The request's own headers, without amendments.
    public var headers: HeaderMap<HeaderValue> { inner.request.request.headers }

    /// Allows methods that the HTTP version does not define, such as `TRACE` in HTTP/1.0.
    public mutating func allowNonStandardMethods(_ v: Bool) {
        inner.state.allowNonStandardMethods = v
    }

    /// Writes the request target in absolute form (`GET http://host/path`), for proxies.
    public mutating func absoluteForm(_ v: Bool) {
        inner.state.absoluteForm = v
    }

    /// Adds a header to the request.
    public mutating func header(_ name: String, _ value: String) throws(HTTP1Error) {
        try inner.request.setHeader(name, value)
        noteConnectionClose()
    }

    /// Adds a header to the request.
    public mutating func header(_ name: HeaderName, _ value: HeaderValue) {
        inner.request.setHeader(name, value)
        noteConnectionClose()
    }

    private mutating func noteConnectionClose() {
        // RFC 9112 section 9.6
        if inner.request.headers.has(.connection, "close") && !inner.closeReason.contains(.clientConnectionClose) {
            inner.closeReason.append(.clientConnectionClose)
        }
    }

    /// Sends a request body even where the method does not allow one.
    public mutating func forceSendBody() {
        inner.forceSendBody = true
    }

    /// Moves on to writing the request.
    public consuming func proceed() -> Call<CallState.SendRequest> {
        Call<CallState.SendRequest>(inner)
    }
}

// MARK: - SendRequest

extension Call where State == CallState.SendRequest {
    /// Writes as much of the request head as fits in `maxBytes`. Call until
    /// `canProceed`. Returns the bytes written.
    public mutating func write(into output: inout [UInt8], maxBytes: Int = .max) throws(HTTP1Error) -> Int {
        try maybeAnalyzeRequest()
        let request = inner.request
        var state = inner.state
        defer { inner.state = state }
        return try withWriter(&output, maxBytes: maxBytes) { (w) throws(HTTP1Error) in
            try writeRequestPrelude(request, &state, &w)
            return w.count
        }
    }

    /// The request method.
    public var method: Method { inner.request.method }
    /// The request URI.
    public var uri: URI { inner.request.uri }
    /// The request version.
    public var version: Version { inner.request.version }

    /// The headers that will be sent, amendments included. Like the crate, a
    /// later value replaces an earlier one with the same name.
    public mutating func headersMap() throws(HTTP1Error) -> HeaderMap<HeaderValue> {
        try maybeAnalyzeRequest()
        var map = HeaderMap<HeaderValue>()
        for (k, v) in inner.request.headers { _ = map.insert(v, for: k) }
        return map
    }

    /// Whether the whole request head has been written.
    public var canProceed: Bool { !inner.state.phase.isPrelude }

    /// Moves on once the request head is written. Returns `nil` (and ends
    /// the exchange) if `canProceed` is false.
    public consuming func proceed() throws(HTTP1Error) -> SendRequestResult? {
        if !canProceed { return nil }
        if inner.state.writer.hasBody {
            if inner.await100Continue {
                return .await100(Call<CallState.Await100>(inner))
            }
            try maybeAnalyzeRequest()
            return .sendBody(Call<CallState.SendBody>(inner))
        }
        return .recvResponse(Call<CallState.RecvResponse>(inner))
    }

    mutating func maybeAnalyzeRequest() throws(HTTP1Error) {
        if inner.analyzed { return }
        let info = try inner.request.analyze(inner.state.writer, allowNonStandardMethods: inner.state.allowNonStandardMethods)
        let method = inner.request.method
        let sendBody = (method.allowRequestBody || inner.forceSendBody) && info.bodyMode.hasBody
        if !sendBody && info.bodyMode.hasBody { throw .bodyNotAllowed }

        let uri = inner.request.uri
        if !info.reqHostHeader && method != .connect, let host = uri.host {
            // No host header was set, and the URI has a host: use it, with
            // the port when it differs from the scheme's default.
            var value = host
            if let port = uri.port, let d = defaultPort(uri.scheme ?? .http), port != d {
                value = "\(host):\(port)"
            }
            try inner.request.setHeader("host", value)
        }
        if let auth = uri.authority {
            if method != .connect {
                if let userinfo = auth.userinfo, !info.reqAuthHeader {
                    let user = userinfo.lastIndex(of: ":").map { String(userinfo[..<$0]) } ?? userinfo
                    let pass = userinfo.lastIndex(of: ":").map { String(userinfo[userinfo.index(after: $0)...]) } ?? ""
                    let creds = Base64.encode(Array("\(user):\(pass)".utf8))
                    try inner.request.setHeader("authorization", "Basic \(creds)")
                }
            } else if !info.reqHostHeader {
                try inner.request.setHeader("host", auth.rawValue)
            }
        }
        if !info.reqBodyHeader && info.bodyMode.hasBody {
            // No body header was set: set one.
            let header = info.bodyMode.bodyHeader
            inner.request.setHeader(header.0, header.1)
        }
        inner.state.writer = info.bodyMode
        inner.analyzed = true
    }
}

extension URI.Authority {
    /// The user info before the last `@`, if any.
    var userinfo: String? {
        // A byte scan: Character search on String is slow, and this runs
        // on every request.
        let utf8 = rawValue.utf8
        guard let at = utf8.lastIndex(of: UInt8(ascii: "@")) else { return nil }
        return String(rawValue[..<at])
    }
}

private func writeRequestPrelude(_ request: AmendedRequest, _ state: inout CallBodyState, _ w: inout Writer) throws(HTTP1Error) {
    let atStart = w.count
    while writeRequestPreludePart(request, &state, &w) {}
    let written = w.count - atStart
    if written > 0 || state.phase == .body { return }
    throw .outputOverflow
}

private func writeRequestPreludePart(_ request: AmendedRequest, _ state: inout CallBodyState, _ w: inout Writer) -> Bool {
    switch state.phase {
    case .line:
        let line = "\(request.method.rawValue) \(request.requestTarget(absoluteForm: state.absoluteForm)) \(request.version)\r\n"
        let ok = w.tryWrite(line)
        if ok { state.phase = .headers(0) }
        return ok
    case .headers(var index):
        let all = request.allHeaders
        if all.isEmpty {
            // Hardening: the crate never ends a head without headers. Write the
            // empty line so the head is complete.
            if w.tryWrite([0x0D, 0x0A]) { state.phase = .body }
            return false
        }
        let last = all.count - 1
        while index < all.count {
            let (name, value) = all[index]
            let end = index == last ? 2 : 0
            let ok = w.tryWrite(size: name.utf8.count + 2 + value.count + 2 + end) { buf in
                buf.append(contentsOf: name.utf8)
                buf.append(contentsOf: [UInt8(ascii: ":"), UInt8(ascii: " ")])
                buf.append(contentsOf: value.bytes)
                buf.append(contentsOf: [0x0D, 0x0A])
                if end > 0 { buf.append(contentsOf: [0x0D, 0x0A]) }
            }
            if !ok { break }
            index += 1
        }
        state.phase = index == all.count ? .body : .headers(index)
        return false
    case .body:
        return false
    }
}

// MARK: - Await100

/// The crate's `MAX_AWAIT_100_RESPONSE_HEADERS`.
let maxAwait100ResponseHeaders = 32

extension Call where State == CallState.Await100 {
    /// Looks for the server's answer to `Expect: 100-continue`.
    ///
    /// Returns 0 while there is not enough input (call `proceed()` if you
    /// waited long enough), or the bytes of a `100 Continue` it consumed. A
    /// final response is left in the input for ``CallState/RecvResponse``.
    public mutating func tryRead100(_ input: ArraySlice<UInt8>) throws(HTTP1Error) -> Int {
        let used: Int
        let status: StatusCode
        do {
            if let (u, head) = try HTTP1Parser.tryParseResponse(
                input, maxHeaders: maxAwait100ResponseHeaders, maxHeadBytes: inner.config.maxHeadBytes)
            {
                used = u
                status = head.status
            } else if let head = try HTTP1Parser.tryParsePartialResponse(input, maxHeaders: maxAwait100ResponseHeaders) {
                // A final status is enough to stop the upload. Leave the bytes
                // for RecvResponse, which will finish reading the headers.
                used = 0
                status = head.status
            } else {
                return 0
            }
        } catch {
            inner.await100Continue = false
            throw error
        }

        if status == .switchingProtocols {
            inner.await100Continue = false
            inner.closeReason.append(.protocolSwitch)
            inner.state.writer = .none()
            return 0
        }
        if !status.isInformational {
            inner.await100Continue = false
            inner.closeReason.append(.not100Continue)
            inner.state.writer = .none()
            return 0
        }
        if used > 0 && status == .continue {
            inner.await100Continue = false
            precondition(inner.state.writer.hasBody)
        }
        return used
    }

    /// Whether it is still worth waiting for `100 Continue`.
    public var canKeepAwait100: Bool { inner.await100Continue }

    /// Moves on: to the body, or to the response if the server refused it.
    public consuming func proceed() -> Await100Result {
        if inner.state.writer.hasBody {
            return .sendBody(Call<CallState.SendBody>(inner))
        }
        return .recvResponse(Call<CallState.RecvResponse>(inner))
    }
}

// MARK: - SendBody

extension Call where State == CallState.SendBody {
    /// Encodes body bytes from `input` into `output`, appending at most
    /// `maxBytes`. Pass an empty `input` to finish the body.
    public mutating func write(
        _ input: ArraySlice<UInt8>,
        into output: inout [UInt8],
        maxBytes: Int = .max
    ) throws(HTTP1Error) -> (consumed: Int, produced: Int) {
        if !input.isEmpty && inner.state.writer.isEnded { throw .bodyContentAfterFinish }
        if let left = inner.state.writer.leftToSend, UInt64(input.count) > left {
            throw .bodyLargerThanContentLength
        }
        var writer = inner.state.writer
        defer { inner.state.writer = writer }
        return withWriter(&output, maxBytes: maxBytes) { w in
            let used = writer.write(input, &w)
            return (used, w.count)
        }
    }

    /// Accounts for `amount` body bytes written straight to the connection.
    /// Only for `Content-Length` bodies.
    public mutating func consumeDirectWrite(_ amount: Int) throws(HTTP1Error) {
        guard let left = inner.state.writer.leftToSend else { throw .bodyIsChunked }
        if UInt64(amount) > left { throw .bodyLargerThanContentLength }
        inner.state.writer.consumeDirectWrite(amount)
    }

    /// How much input fits in `outputLength` bytes of output.
    public func calculateMaxInput(_ outputLength: Int) -> Int {
        if !isChunked { return outputLength }
        return HTTP1.calculateMaxInput(outputLength)
    }

    /// Whether the body is sent chunked.
    public var isChunked: Bool { inner.state.writer.isChunked }

    /// Whether the body is finished.
    public var canProceed: Bool { inner.state.writer.isEnded }

    /// Moves on to the response. Returns `nil` (and ends the exchange) if the
    /// body is not finished.
    public consuming func proceed() -> Call<CallState.RecvResponse>? {
        if !canProceed { return nil }
        return Call<CallState.RecvResponse>(inner)
    }
}

// MARK: - RecvResponse

extension Call where State == CallState.RecvResponse {
    /// Tries to read the response head from `input`.
    ///
    /// Returns `(0, nil)` until `input` holds a complete head. Informational
    /// responses other than `101` are consumed and return `(n, nil)`.
    /// With `allowPartialRedirect`, a redirect from a broken server that never
    /// ends its head is accepted once its `Location` is complete.
    public mutating func tryResponse(
        _ input: ArraySlice<UInt8>,
        allowPartialRedirect: Bool
    ) throws(HTTP1Error) -> (consumed: Int, response: ResponseHead?) {
        guard let (used, response) = try doTryResponse(input, allowPartialRedirect) else { return (0, nil) }

        // RFC 9110: all 1xx responses are informational and consumed, except
        // 101 Switching Protocols, which is returned to the caller.
        let status = response.status
        if status == .continue {
            // A delayed 100 Continue.
            inner.await100Continue = false
            return (used, nil)
        } else if status == .switchingProtocols {
            inner.closeReason.append(.protocolSwitch)
        } else if status.isInformational {
            return (used, nil)
        }

        inner.status = status
        if inner.request.method == .connect && status.isSuccess {
            inner.closeReason.append(.connectTunnel)
        }
        // We want the last Location header.
        inner.location = response.headers.values(for: .location).last

        let hasClose = response.headers.has(.connection, "close")
        let hasKeepAlive = response.headers.has(.connection, "keep-alive")
        if hasClose {
            inner.closeReason.append(.serverConnectionClose)
        } else if response.version == .http10 && !hasKeepAlive {
            inner.closeReason.append(.http10DefaultClose)
        }
        return (used, response)
    }

    private mutating func doTryResponse(_ input: ArraySlice<UInt8>, _ allowPartialRedirect: Bool) throws(HTTP1Error) -> (Int, ResponseHead)? {
        guard
            let (used, response) = try HTTP1Parser.tryParseResponse(
                input, maxHeaders: inner.config.maxHeaders, maxHeadBytes: inner.config.maxHeadBytes)
        else {
            if !allowPartialRedirect { return nil }
            // A workaround for broken servers that send a redirect without the
            // final empty line: parse what is there, and accept a redirect
            // that has its Location header.
            guard var r = try HTTP1Parser.tryParsePartialResponse(input, maxHeaders: inner.config.maxHeaders) else {
                return nil
            }
            if !(r.status.isRedirection && r.headers.contains(.location)) { return nil }
            // The connection is not usable after a partial response.
            _ = r.headers.insert(HeaderValue(static: "close"), for: .connection)
            // Without a complete head there is no body to read.
            inner.state.reader = .noBody
            return (input.count, r)
        }
        if response.status == .continue {
            // RFC 9110 section 15.2 allows header fields on 1xx; ignore them.
            return (used, response)
        }
        inner.state.reader = try BodyReader.forResponse(
            http10: response.version == .http10,
            method: inner.request.method,
            statusCode: response.status.code,
            forceRecv: inner.forceRecvBody,
            headers: response.headers)
        return (used, response)
    }

    /// Whether a response head has been read.
    public var canProceed: Bool { inner.state.reader != nil }

    /// Moves on once a response head is read. Returns `nil` (and ends the
    /// exchange) if `canProceed` is false.
    public consuming func proceed() -> RecvResponseResult? {
        guard let reader = inner.state.reader else { return nil }
        if inner.state.needResponseBody {
            if reader == .closeDelimited {
                inner.closeReason.append(.closeDelimitedBody)
            }
            return .recvBody(Call<CallState.RecvBody>(inner))
        }
        if inner.isRedirect {
            return .redirect(Call<CallState.Redirect>(inner))
        }
        return .cleanup(Call<CallState.Cleanup>(inner))
    }

    /// Reads a response body even where the method or status forbids one.
    public mutating func forceRecvBody() {
        inner.forceRecvBody = true
    }
}

// MARK: - RecvBody

extension Call where State == CallState.RecvBody {
    /// Decodes body bytes from `input` into `output`, appending at most `maxBytes`.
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

    /// Makes ``read(_:into:maxBytes:)`` stop at the end of each chunk.
    public mutating func stopOnChunkBoundary(_ enabled: Bool) {
        inner.state.stopOnChunkBoundary = enabled
    }

    /// Whether the reader is between two chunks.
    public var isOnChunkBoundary: Bool { inner.state.reader?.isOnChunkBoundary ?? false }

    /// How the response body is framed.
    public var bodyMode: BodyMode { inner.state.reader?.bodyMode ?? .noBody }

    /// Whether the body is finished, or is close delimited (it ends when the
    /// connection closes, so the caller decides).
    public var canProceed: Bool { isEnded || inner.state.reader == .closeDelimited }

    var isEnded: Bool { inner.state.reader?.isEnded ?? true }

    /// Whether a chunked body has reached its last chunk.
    public var isEndedChunked: Bool { inner.state.reader?.isEndedChunked ?? false }

    /// Moves on. Returns `nil` (and ends the exchange) if `canProceed` is false.
    public consuming func proceed() -> RecvBodyResult? {
        if !canProceed { return nil }
        if inner.isRedirect {
            return .redirect(Call<CallState.Redirect>(inner))
        }
        return .cleanup(Call<CallState.Cleanup>(inner))
    }
}

// MARK: - Redirect

extension Call where State == CallState.Redirect {
    /// Builds the request that follows the redirect, or returns `nil` when the
    /// redirect must not be followed automatically (a `307`/`308` for a
    /// method with a body, or for `DELETE`).
    ///
    /// The previous request is moved into the new call, so this can be done once.
    public mutating func asNewCall(_ redirectAuthHeaders: RedirectAuthHeaders) throws(HTTP1Error) -> Call<CallState.Prepare>? {
        guard let header = inner.location else { throw .noLocationHeader }
        guard let location = try? header.string() else {
            throw .badLocationHeader(String(decoding: header.bytes, as: UTF8.self))
        }
        let status = inner.status!
        let method = inner.request.method
        let uri = try inner.request.newURI(fromLocation: location)

        let newMethod: Method
        if status == .temporaryRedirect || status == .permanentRedirect {
            // Only resend requests that cannot have a body. DELETE is
            // intentionally excluded.
            if method.needRequestBody || method == .delete { return nil }
            newMethod = method
        } else {
            // As curl does: POST, PUT and others change to GET.
            newMethod = method == .get || method == .head ? method : .get
        }

        var (request, casing) = inner.request.takeRequest()
        request.method = newMethod
        let keepAuth: Bool
        switch redirectAuthHeaders {
        case .never: keepAuth = false
        case .sameHost: keepAuth = canRedirectAuthHeader(request.uri, uri)
        }
        request.uri = uri
        if !keepAuth {
            _ = request.headers.removeValues(for: .authorization)
        }
        _ = request.headers.removeValues(for: .cookie)
        _ = request.headers.removeValues(for: .contentLength)
        return Call<CallState.Prepare>(request: request, headerCasing: casing, config: inner.config)
    }

    /// The redirect status.
    public var status: StatusCode { inner.status! }

    /// Whether the connection must be closed rather than reused.
    public var mustCloseConnection: Bool { closeReason != nil }

    /// The first recorded reason to close the connection, if any.
    public var closeReason: CloseReason? { inner.closeReason.first }

    /// Moves on to cleanup.
    public consuming func proceed() -> Call<CallState.Cleanup> {
        Call<CallState.Cleanup>(inner)
    }
}

private func canRedirectAuthHeader(_ prev: URI, _ next: URI) -> Bool {
    prev.host == next.host && (prev.scheme == next.scheme || next.scheme == .https)
}

// MARK: - Cleanup

extension Call where State == CallState.Cleanup {
    /// Whether the connection must be closed rather than reused.
    public var mustCloseConnection: Bool { closeReason != nil }

    /// The first recorded reason to close the connection, if any.
    public var closeReason: CloseReason? { inner.closeReason.first }
}
