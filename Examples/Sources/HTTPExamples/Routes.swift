// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

import HTTP

/// HTTPHello's routes, plus `POST /echo`, which returns the request body.
public enum Routes {
    public static let hello = Array("Hello, world!\n".utf8)

    public static func handle(_ request: RequestHead, _ body: [UInt8]) async -> (ResponseHead, [UInt8]) {
        switch (request.method, request.uri.path) {
        case (.get, "/"), (.head, "/"):
            return (response(200, contentType: "text/plain", length: hello.count), hello)
        case (.post, "/echo"):
            return (response(200, contentType: "application/octet-stream", length: body.count), body)
        default:
            return (response(404, length: 0), [])
        }
    }

    static func response(_ code: UInt16, contentType: StaticString? = nil, length: Int) -> ResponseHead {
        var head = ResponseHead(status: try! StatusCode(code))
        if let contentType { head.headers.insert(HeaderValue(static: contentType), for: .contentType) }
        head.headers.insert(HeaderValue(length), for: .contentLength)
        return head
    }
}
