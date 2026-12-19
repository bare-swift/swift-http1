# ``HTTP1``

A sans-IO HTTP/1.1 state machine for servers and clients, translated from the Rust `ureq-proto` crate.

## Overview

`HTTP1` is the protocol layer of the bare-swift HTTP stack described in RFC-0048. It never
reads or writes a socket. Each call takes the bytes you have read, reports how many it used,
and appends the bytes to send to an `[UInt8]` you own. It decides body framing, handles
`Expect: 100-continue`, and says whether the connection can be reused.

The stages of an exchange are noncopyable types. Each step consumes the current stage and
returns the next, so the compiler rejects out-of-order use.

```swift
import HTTP
import HTTP1

var reply = Reply()
let (used, request) = try reply.tryRequest(input[...])
```

A server goes through ``Reply``: ``ReplyState/RecvRequest``, then ``ReplyState/Send100`` or
``ReplyState/RecvBody`` when the request has a body, then ``ReplyState/ProvideResponse``,
``ReplyState/SendResponse``, ``ReplyState/SendBody`` and ``ReplyState/Cleanup``.

A client goes through ``Call``: ``CallState/Prepare``, ``CallState/SendRequest``,
``CallState/SendBody`` or ``CallState/Await100``, ``CallState/RecvResponse``,
``CallState/RecvBody``, then ``CallState/Redirect`` or ``CallState/Cleanup``.

Limits on header count, head size and chunk size lines are set with ``ServerConfig`` and
``ClientConfig``.

## Topics

### Server

- ``Reply``
- ``ReplyState``
- ``RecvRequestResult``
- ``SendResponseResult``
- ``ServerConfig``

### Client

- ``Call``
- ``CallState``
- ``SendRequestResult``
- ``Await100Result``
- ``RecvResponseResult``
- ``RecvBodyResult``
- ``RedirectAuthHeaders``
- ``HeaderCasing``
- ``ClientConfig``

### Framing and connections

- ``BodyMode``
- ``CloseReason``
- ``HTTP1Parser``

### Errors

- ``HTTP1Error``
