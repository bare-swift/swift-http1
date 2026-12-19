# Test-parity exceptions

Per [RFC-0002](https://github.com/bare-swift/bare-swift/blob/main/rfcs/0002-test-parity-policy.md), this file records how the tests differ from upstream.

## Source: `ureq-proto` 0.7.2 (algesten/ureq-proto)

Ported:
- Server scenario tests (`server/test/*.rs`): `ServerRecvRequestTests`, `ServerSend100Tests`, `ServerRecvBodyTests`, `ServerProvideResponseTests`, `ServerSendResponseTests`, `ServerSendBodyTests`, `ServerCleanupTests`, `ServerHTTP10Tests`. The `server/mod.rs` flow tests are in `ServerFlowTests`.
- Client scenario tests (`client/test/*.rs`): `ClientPrepareTests`, `ClientSendRequestTests`, `ClientSendBodyTests`, `ClientAwait100Tests`, `ClientRecvResponseTests`, `ClientRecvBodyTests`, `ClientRedirectTests`, `ClientCleanupTests`. The `client/mod.rs` flow tests are in `ClientFlowTests`.
- `error.rs` `tests_client`: `ClientErrorTests`.
- `client/rawheaders.rs`: `RawHeaderTests`. `client/amended.rs` and its `transfer_encoding_tests`: `AmendedRequestTests`.
- `body.rs`, `chunk.rs`, `parser.rs`, `ext.rs`, `server/amended.rs`: `BodyTests`, `DechunkerTests`, `ParserTests`, `HeaderTokenTests`, `AmendedResponseTests`.

Not ported:
- **`client/amended.rs` `join_things`.** It prints a parsed URI and asserts nothing.
- **`util.rs` `ArrayVec` tests.** `array_vec_partial_eq_supports_non_eq_elements`, `array_vec_default_supports_non_copy_elements_and_large_capacities` and `array_vec_default_supports_zero_capacity` test a generic fixed-capacity vector that this port does not need. The server keeps close reasons in `CloseReasons` (at most four, no duplicates); `CloseReasonsTests` ports `array_vec_equality_uses_active_elements` and `array_vec_try_push_checks_capacity` against it. The client keeps a plain `[CloseReason]`.
- **`rawheaders.rs` `validates_names_and_values`, "bad uri" case.** In the crate it is a `Request::builder()` error that `header_raw` passes through. Here a `URI` is parsed before a `RequestHead` exists, so there is nothing to pass through. The name and value cases are ported.
- **`client/mod.rs` `reasonable_sizes`.** It checks `size_of` against Rust stack sizes. `ClientFlowTests.reasonableSizes` checks that the state shared by every `Call` and `Reply` stage stays at or under 600 bytes (`MemoryLayout`).
- **Doc tests.**

Other differences:
- **Types.** `Request<()>` and `Response<()>` are `RequestHead` and `ResponseHead` from swift-http. `http::Extensions` does not exist there, so `header_raw` becomes `HeaderCasing` plus `RequestHead.appendRaw(_:_:casing:)`, passed to `Call(request:headerCasing:config:)`.
- **Buffers.** Output appends to an `inout [UInt8]` with a `maxBytes` limit instead of writing into a `&mut [u8]` (RFC-0048 D5). Tests that pass a short slice pass `maxBytes`.
- **`Send100::accept`** returns only the next `Reply`; the caller reads the bytes written from its output buffer. `Reply::new` and `Call::new` cannot fail here, so they do not throw.
- **Error names.** `HttpParseTooManyHeaders` is `tooManyHeaders`; `ChunkLenNotAscii` is `chunkLenNotASCII`; `TransferEncodingInHttp10` is `transferEncodingInHTTP10`. RFC-0048 D6 calls the chunk size line error `chunkSize`; the crate's `ChunkExpectedCrLf` is kept instead.
- **`should_panic` tests** use Swift Testing exit tests: `#expect(processExitsWith: .failure)`.
- **`#expect` and noncopyable values.** `#expect` cannot take a noncopyable value, so tests copy the property they check into a local first.

Hardening beyond the crate:
- **Chunk size lines.** Hex digits are parsed strictly (the crate's `u64::from_str_radix` would accept a leading `+`). A size line still missing its CRLF after `maxChunkSizeLineBytes` is rejected at once instead of waiting for more input.
- **Head size.** `maxHeadBytes` (RFC-0048 D6) rejects a head that is too large, complete or not, with `headTooLarge`.
- **Requests with no headers.** A client request whose head has no headers at all still ends with a blank line.

## Added tests

- `LimitTests` (RFC-0048 D6): the defaults, `maxHeaders` on both sides, `maxHeadBytes` for complete and partial heads and at the exact limit, chunk size line limits on both sides, and pipelined input left with the caller.
- `SmugglingTests` (RFC-0048 D7): `Transfer-Encoding` with `Content-Length`, `chunked` not last, other codings, `Transfer-Encoding` in HTTP/1.0, conflicting and matching `Content-Length` values, invalid `Content-Length`, obsolete line folding, whitespace before the colon, a chunked body that looks like a request, and a response with both headers (Transfer-Encoding wins).
