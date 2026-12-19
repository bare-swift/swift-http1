// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

import HTTP
import HTTPParse

/// Bridges `swift-httparse` heads to `swift-http` heads. The crate's `parser` module.
///
/// Every function returns `nil` while `input` does not yet hold a complete head.
public enum HTTP1Parser {
    /// Parses a request head. Returns the bytes consumed and the head once complete.
    public static func tryParseRequest(
        _ input: ArraySlice<UInt8>,
        maxHeaders: Int = 128,
        maxHeadBytes: Int = Int.max
    ) throws(HTTP1Error) -> (consumed: Int, head: RequestHead)? {
        let parser = HTTPParser(config: HTTPParserConfig(maxHeaders: maxHeaders))
        let status: ParseStatus<HTTPRequestHead>
        do {
            status = try parser.parseRequest(input)
        } catch {
            throw map(error)
        }
        guard case .complete(let req) = status else {
            if input.count > maxHeadBytes { throw .headTooLarge }
            return nil
        }
        if req.headLength > maxHeadBytes { throw .headTooLarge }

        let version: Version
        switch req.version {
        case 0: version = .http10
        case 1: version = .http11
        default: throw .unsupportedVersion
        }
        let method = (try? Method(req.method)) ?? .get
        let uri: URI
        do {
            uri = try URI(req.path)
        } catch {
            throw .httpParseFail(error.description)
        }
        let headers = try headerMap(req.headers)
        return (req.headLength, RequestHead(method: method, uri: uri, version: version, headers: headers))
    }

    /// Parses a response head. Returns the bytes consumed and the head once complete.
    public static func tryParseResponse(
        _ input: ArraySlice<UInt8>,
        maxHeaders: Int = 128,
        maxHeadBytes: Int = Int.max
    ) throws(HTTP1Error) -> (consumed: Int, head: ResponseHead)? {
        let parser = HTTPParser(config: HTTPParserConfig(maxHeaders: maxHeaders))
        let status: ParseStatus<HTTPResponseHead>
        do {
            status = try parser.parseResponse(input)
        } catch {
            throw map(error)
        }
        guard case .complete(let res) = status else {
            if input.count > maxHeadBytes { throw .headTooLarge }
            return nil
        }
        if res.headLength > maxHeadBytes { throw .headTooLarge }
        return (res.headLength, try responseHead(res))
    }

    /// Parses the status line and every complete header line of a response
    /// whose head is not finished yet.
    ///
    /// Returns `nil` until the status line is complete. httparse reports the
    /// fields it parsed before running out of input; this port gets the same
    /// result by parsing the complete lines with an empty line appended.
    public static func tryParsePartialResponse(
        _ input: ArraySlice<UInt8>,
        maxHeaders: Int = 128
    ) throws(HTTP1Error) -> ResponseHead? {
        if let (_, head) = try tryParseResponse(input, maxHeaders: maxHeaders) {
            return head
        }
        guard let lastLF = input.lastIndex(of: UInt8(ascii: "\n")) else { return nil }
        var lines = Array(input[input.startIndex...lastLF])
        lines.append(contentsOf: [0x0D, 0x0A])
        let parser = HTTPParser(config: HTTPParserConfig(maxHeaders: maxHeaders))
        do {
            guard case .complete(let res) = try parser.parseResponse(lines[...]) else { return nil }
            return try responseHead(res)
        } catch let error as HTTPParseError {
            throw map(error)
        } catch let error as HTTP1Error {
            throw error
        } catch {
            throw .httpParseFail("\(error)")
        }
    }

    private static func responseHead(_ res: HTTPResponseHead) throws(HTTP1Error) -> ResponseHead {
        let version: Version
        switch res.version {
        case 0: version = .http10
        case 1: version = .http11
        default: throw .unsupportedVersion
        }
        let status: StatusCode
        do {
            status = try StatusCode(res.code)
        } catch {
            let digits = String(res.code)
            throw .httpParseFail("invalid status code: \(String(repeating: "0", count: max(0, 3 - digits.count)))\(digits)")
        }
        return ResponseHead(status: status, version: version, headers: try headerMap(res.headers))
    }

    private static func headerMap(_ headers: [HTTPHeader]) throws(HTTP1Error) -> HeaderMap<HeaderValue> {
        var map = HeaderMap<HeaderValue>()
        for h in headers {
            do {
                let name = try HeaderName(h.name)
                let value = try HeaderValue(bytes: h.value)
                _ = try map.tryAppend(value, for: name)
            } catch {
                throw .httpParseFail(error.description)
            }
        }
        return map
    }

    private static func map(_ error: HTTPParseError) -> HTTP1Error {
        error == .tooManyHeaders ? .tooManyHeaders : .httpParseFail(error.description)
    }
}
