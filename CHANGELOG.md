# Changelog

All notable changes to this package are documented here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the package uses [Semantic Versioning](https://semver.org/).

## [0.1.1] - 2026-12-25

### Changed

- Faster request writing, with no API change. Header checks (`Connection`, `Transfer-Encoding`, `Expect`, and the rest) look names up through the map's index instead of scanning every header, token checks scan bytes, and the user info in the URI is found by bytes. The full gain needs swift-http 0.1.1, which SwiftPM picks up when it resolves.

### Removed

- `Examples/` moved to [swift-http-server](https://github.com/bare-swift/swift-http-server) (RFC-0050 D2), including the `Date` header and graceful shutdown added to `Serve` since 0.1.0.

## [0.1.0] - 2026-12-19

### Added

- `Reply<State>`, the server state machine: `RecvRequest`, `Send100`, `RecvBody`, `ProvideResponse`, `SendResponse`, `SendBody` and `Cleanup`, as noncopyable typestate.
- `Call<State>`, the client state machine: `Prepare`, `SendRequest`, `Await100`, `SendBody`, `RecvResponse`, `RecvBody`, `Redirect` and `Cleanup`, with `RedirectAuthHeaders`.
- Body framing for `Content-Length`, chunked and close-delimited bodies, in both directions. `BodyMode` reports which one applies.
- `CloseReason`, and keep-alive decisions for HTTP/1.0 and HTTP/1.1.
- `ServerConfig` and `ClientConfig` with `maxHeaders`, `maxHeadBytes` and `maxChunkSizeLineBytes` (RFC-0048 D6).
- `HTTP1Parser`, request and response head parsing on top of `swift-httparse`, including partial redirect responses.
- `HeaderCasing` and `RequestHead.appendRaw(_:_:casing:)`, the port of `header_raw`.
- `HTTP1Error`, a non-frozen error enum.
- `Examples/`: `Serve`, `Fetch` and `ServeLoad`, on `swift-net`.
