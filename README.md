# swift-http1

A sans-IO HTTP/1.1 state machine for Swift, for both servers (`Reply`) and clients (`Call`). It's translated from the Rust [`ureq-proto`](https://crates.io/crates/ureq-proto) crate (0.7.2). It's Sendable and Foundation-free.

Part of the [bare-swift](https://github.com/bare-swift) ecosystem. The design is [RFC-0048](https://github.com/bare-swift/bare-swift/blob/main/rfcs/0048-http1-connection-layer.md). It reads and writes the types from [swift-http](https://github.com/bare-swift/swift-http) and parses heads with [swift-httparse](https://github.com/bare-swift/swift-httparse).

"Sans-IO" means the package never touches a socket. You hand it the bytes you read and it tells you how many it used. It appends the bytes to write to a buffer you own. It decides body framing (`Content-Length`, chunked, or close-delimited), `Expect: 100-continue`, and whether the connection can be reused.

## Install

```swift
.package(url: "https://github.com/bare-swift/swift-http1.git", from: "0.1.0")
```

```swift
.product(name: "HTTP1", package: "swift-http1")
```

## Usage

Each stage of an exchange is its own noncopyable type, and each step consumes it. The compiler stops you from sending a response before reading the request, or from using a stage twice.

```swift
import HTTP
import HTTP1

// Server: read a request head from `input` (bytes from the socket).
var reply = Reply()
let (used, request) = try reply.tryRequest(input[...])
guard let request else { return }  // read more bytes and call again
// ... drop `used` bytes from input ...

guard let next = reply.proceed() else { return }
let provide: Reply<ReplyState.ProvideResponse>
switch consume next {
case .send100(let send100): provide = send100.reject()
case .recvBody(var body):
    // body.read(input[...], into: &bodyBytes) until body.isEnded
    provide = body.proceed()
case .provideResponse(let p): provide = p
}

var head = ResponseHead(status: .ok)
head.headers.insert(HeaderValue(5), for: .contentLength)
var output: [UInt8] = []
var send = try provide.provide(head)
_ = try send.write(into: &output)
guard case .sendBody(var sendBody) = send.proceed() else { return }
_ = try sendBody.write(Array("hello".utf8)[...], into: &output)
let cleanup = sendBody.proceed()
// write `output` to the socket; close it if cleanup.mustCloseConnection
```

A client runs the same way with `Call`: `Prepare` → `SendRequest` → `SendBody` or `Await100` → `RecvResponse` → `RecvBody` → `Redirect` or `Cleanup`.

[Examples/](Examples) has a working server and client on [swift-net](https://github.com/bare-swift/swift-net): `swift run Serve`, then `swift run Fetch`. `Serve` shuts down gracefully on SIGTERM or Control-C, using [swift-signal](https://github.com/bare-swift/swift-signal).

## Limits

Limits are configuration with safe defaults, on `ServerConfig` and `ClientConfig`:

| Limit | Default | On violation |
| --- | --- | --- |
| `maxHeaders` | 128 | `HTTP1Error.tooManyHeaders` |
| `maxHeadBytes` | 64 KiB | `HTTP1Error.headTooLarge` (answer 431) |
| `maxChunkSizeLineBytes` | 20 | `HTTP1Error.chunkExpectedCrLf` |

Body size is not capped: you see every body byte and decide. Requests that could be smuggled are rejected: `Transfer-Encoding` with `Content-Length`, `chunked` not last, conflicting `Content-Length` values, and obsolete line folding.

## Scope

The crate keeps header casing for `header_raw` in the request's `Extensions`. `swift-http` has no extensions, so `HeaderCasing` travels next to the request instead (`RequestHead.appendRaw(_:_:casing:)`). See [Tests/Vectors/EXCEPTIONS.md](Tests/Vectors/EXCEPTIONS.md).

## License

Apache 2.0 with LLVM exception. See [NOTICE](NOTICE) for the upstream crate's license.
