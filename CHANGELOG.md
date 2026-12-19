# Changelog

All notable changes to this package are documented here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the package uses [Semantic Versioning](https://semver.org/).

## [Unreleased]

### Changed

- `Examples/Serve` sends a `Date` header, using swift-httpdate.
- `Examples/Serve` shuts down gracefully on SIGTERM or Control-C (swift-signal): it stops accepting, closes idle connections, and lets requests in flight finish with `connection: close`. Keep-alive connections idle for 30 seconds are closed (`Server.Options.idleTimeout`).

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
