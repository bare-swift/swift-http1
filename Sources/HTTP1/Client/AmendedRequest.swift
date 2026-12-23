// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

import HTTP

/// Header-name spellings to use on the wire instead of the lower-case form.
///
/// This is the port of `ureq-proto`'s `header_raw` escape hatch for servers
/// that compare header names case-sensitively. The crate keeps the casing in
/// the request's `Extensions`; `swift-http` has no extensions, so the casing
/// travels next to the request head instead. Build both with
/// `RequestHead.appendRaw(_:_:casing:)` and pass them to
/// ``Call/init(request:headerCasing:config:)``.
///
/// Casing belongs to a value's position among the values with the same
/// case-insensitive name. Headers the protocol adds use their normal casing.
public struct HeaderCasing: Sendable, Equatable {
    struct Entry: Sendable, Equatable {
        var name: HeaderName
        var index: Int
        var casing: String
    }

    var entries: [Entry] = []

    /// No custom casing.
    public init() {}

    func spelling(_ name: HeaderName, _ index: Int) -> String {
        entries.first { $0.name == name && $0.index == index }?.casing ?? name.rawValue
    }
}

extension RequestHead {
    /// Appends a header and records the exact spelling of its name in `casing`.
    /// The crate's `header_raw`. Names and values are validated as for any header.
    public mutating func appendRaw(_ name: String, _ value: [UInt8], casing: inout HeaderCasing) throws(HTTP1Error) {
        let key: HeaderName
        let headerValue: HeaderValue
        do {
            key = try HeaderName(name)
            headerValue = try HeaderValue(bytes: value)
        } catch {
            throw .badHeader(error.description)
        }
        let index = headers.values(for: key).count
        _ = headers.append(headerValue, for: key)
        if let i = casing.entries.firstIndex(where: { $0.name == key && $0.index == index }) {
            casing.entries[i].casing = name
        } else {
            casing.entries.append(.init(name: key, index: index, casing: name))
        }
    }
}

/// A request plus the headers the state machine adds. Added headers come
/// first. The crate's `client::amended::AmendedRequest`.
struct AmendedRequest: Sendable {
    var request: RequestHead
    var casing: HeaderCasing
    var added: [(name: HeaderName, value: HeaderValue)] = []

    init(_ request: RequestHead, casing: HeaderCasing) {
        self.request = request
        self.casing = casing
    }

    mutating func takeRequest() -> (RequestHead, HeaderCasing) {
        defer {
            request = RequestHead()
            casing = HeaderCasing()
        }
        return (request, casing)
    }

    var uri: URI { request.uri }
    var method: Method { request.method }
    var version: Version { request.version }

    /// The request line target: the authority for `CONNECT`, otherwise the
    /// path and query, in absolute form when asked.
    func requestTarget(absoluteForm: Bool) -> String {
        let target: String
        if method == .connect {
            target = uri.authority?.rawValue ?? ""
        } else {
            target = uri.pathAndQuery?.rawValue ?? "/"
        }
        var out = ""
        if absoluteForm && method != .connect, let scheme = uri.scheme, let host = uri.host {
            // Not the authority: the userinfo must not end up in the request line.
            out += "\(scheme.rawValue)://\(host)"
            if let port = uri.port, port != defaultPort(scheme) {
                out += ":\(port)"
            }
        }
        if target.hasPrefix("?") { out += "/" }
        out += target
        return out
    }

    mutating func setHeader(_ name: HeaderName, _ value: HeaderValue) {
        added.append((name, value))
    }

    mutating func setHeader(_ name: String, _ value: String) throws(HTTP1Error) {
        do {
            added.append((try HeaderName(name), try HeaderValue(value)))
        } catch {
            throw .badHeader(error.description)
        }
    }

    /// Added headers, then the request's own.
    var headers: [(name: HeaderName, value: HeaderValue)] {
        var all = added
        for h in request.headers { all.append(h) }
        return all
    }

    /// Like ``headers``, but with the wire spelling of each name.
    var allHeaders: [(name: String, value: HeaderValue)] {
        var all = added.map { ($0.name.rawValue, $0.value) }
        all.reserveCapacity(added.count + request.headers.count)
        if casing.entries.isEmpty {
            // No custom spelling: every name is written as it is stored.
            for (name, value) in request.headers { all.append((name.rawValue, value)) }
            return all
        }
        var seen: [HeaderName: Int] = [:]
        for (name, value) in request.headers {
            let index = seen[name, default: 0]
            seen[name] = index + 1
            all.append((casing.spelling(name, index), value))
        }
        return all
    }

    var headersCount: Int { added.count + request.headers.count }

    private func values(_ key: HeaderName) -> [HeaderValue] {
        if added.isEmpty { return request.headers.values(for: key) }
        return added.filter { $0.name == key }.map(\.value) + request.headers.values(for: key)
    }

    struct Info {
        var bodyMode: BodyWriter
        var reqHostHeader: Bool
        var reqAuthHeader: Bool
        var reqBodyHeader: Bool
    }

    func analyze(_ wantedMode: BodyWriter, allowNonStandardMethods: Bool) throws(HTTP1Error) -> Info {
        if !allowNonStandardMethods {
            try method.verifyVersion(version)
        }
        let hosts = values(.host)
        if hosts.count > 1 { throw .tooManyHostHeaders }
        let lengths = values(.contentLength)
        if lengths.count > 1 { throw .tooManyContentLengthHeaders }

        var reqHostHeader = false
        if let h = hosts.first {
            guard (try? h.string()) != nil else { throw .badHostHeader }
            reqHostHeader = true
        }
        var reqAuthHeader = false
        if let h = values(.authorization).first {
            guard (try? h.string()) != nil else { throw .badAuthorizationHeader }
            reqAuthHeader = true
        }
        // We control what we send: a single header line holding a single number.
        let contentLength = try lengths.first.map { v throws(HTTP1Error) in try parseContentLengthValue(Array(v.bytes)) }
        let hasChunked = values(.transferEncoding).contains { headerValue($0, hasToken: "chunked") }
        // RFC 9112 section 6.1: a sender MUST NOT send Content-Length with Transfer-Encoding.
        if hasChunked && contentLength != nil { throw .conflictingBodyHeaders }

        let bodyMode: BodyWriter
        if hasChunked {
            bodyMode = .chunked()
        } else if let n = contentLength {
            bodyMode = .sized(n)
        } else {
            bodyMode = wantedMode
        }
        return Info(
            bodyMode: bodyMode, reqHostHeader: reqHostHeader, reqAuthHeader: reqAuthHeader,
            reqBodyHeader: hasChunked || contentLength != nil)
    }

    func newURI(fromLocation location: String) throws(HTTP1Error) -> URI {
        try joinLocation(uri, location)
    }
}

func defaultPort(_ scheme: URI.Scheme) -> UInt16? {
    if scheme == .https { return 443 }
    if scheme == .http { return 80 }
    return nil
}

/// Resolves a `Location` value against the URI of the previous request.
func joinLocation(_ base: URI, _ location: String) throws(HTTP1Error) -> URI {
    if let parsed = try? URI(location), parsed.scheme != nil {
        // Location is a complete URI.
        return parsed
    }
    var parts = base.parts
    if location.hasPrefix("//") {
        // A network-path reference holds its own authority and inherits only
        // the scheme of the base URI (RFC 3986 section 4.2).
        guard let scheme = parts.scheme else { throw .badLocationHeader(location) }
        guard let joined = try? URI("\(scheme.rawValue):\(location)") else { throw .badLocationHeader(location) }
        return joined
    }
    if location.hasPrefix("/") {
        // Root-relative: keep the authority, replace the path.
        guard let pq = try? URI.PathAndQuery(location) else { throw .badLocationHeader(location) }
        parts.pathAndQuery = pq
    } else {
        // Relative, such as y/foo.html, ../ or ./, against the base path.
        let basePath = parts.pathAndQuery?.path ?? "/"
        let total = try joinRelative(basePath.isEmpty ? "/" : basePath, location)
        guard let pq = try? URI.PathAndQuery(total) else { throw .badLocationHeader(location) }
        parts.pathAndQuery = pq
    }
    guard let uri = try? URI(parts: parts) else { throw .badLocationHeader(location) }
    return uri
}

func joinRelative(_ basePath: String, _ location: String) throws(HTTP1Error) -> String {
    precondition(!basePath.isEmpty)
    precondition(!location.hasPrefix("/"))
    var joiner = basePath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
    // "/" => ["", ""], "/foo" => ["", "foo"], "/foo/" => ["", "foo", ""]
    if joiner.count > 1 { joiner.removeLast() }
    for segment in location.split(separator: "/", omittingEmptySubsequences: false) {
        if segment == "." {
            continue
        } else if segment == ".." {
            if joiner.count == 1 { throw .badLocationHeader(location) }
            joiner.removeLast()
        } else {
            joiner.append(String(segment))
        }
    }
    return joiner.joined(separator: "/")
}
