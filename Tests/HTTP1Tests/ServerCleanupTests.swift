// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

import HTTP
import Testing

@testable import HTTP1

/// Port of `server/test/state_cleanup.rs`.
@Suite struct ServerCleanupTests {
    private func cleanup(_ scenario: Scenario, _ res: ResponseHead = response(200, [("content-length", "0")]))
        -> (mustClose: Bool, reasons: [CloseReason])
    {
        let reply = scenario.response(res).toCleanup()
        return (reply.mustCloseConnection, reply.inner.closeReason.reasons)
    }

    @Test func http10WithKeepAlive() {
        #expect(!cleanup(Scenario.get("/path").version(.http10).header("connection", "keep-alive")).mustClose)
    }

    @Test func reuseConnection() {
        #expect(!cleanup(.get("/path")).mustClose)
    }

    @Test func closeDueToClientConnectionClose() {
        let r = cleanup(Scenario.get("/path").header("connection", "close"))
        #expect(r.mustClose)
        #expect(r.reasons.first == .clientConnectionClose)
    }

    @Test func closeDueToServerConnectionClose() {
        let r = cleanup(.get("/path"), response(200, [("connection", "close"), ("content-length", "0")]))
        #expect(r.mustClose)
        #expect(r.reasons.first == .serverConnectionClose)
    }

    @Test func closeDueToServerConnectionCloseToken() {
        for value in ["Close", "upgrade, Close"] {
            let r = cleanup(.get("/path"), response(200, [("connection", value), ("content-length", "0")]))
            #expect(r.reasons.contains(.serverConnectionClose))
        }
    }

    @Test func closeDueToHTTP10() {
        let r = cleanup(Scenario.get("/path").version(.http10))
        #expect(r.mustClose)
        #expect(r.reasons.first == .closeDelimitedBody)
    }

    @Test func closeDueToClientConnectionCloseCapitalized() {
        let r = cleanup(Scenario.get("/path").header("connection", "Close"))
        #expect(r.mustClose)
        #expect(r.reasons.contains(.clientConnectionClose))
    }

    @Test func closeDueToClientConnectionCloseInList() {
        let r = cleanup(Scenario.get("/path").header("connection", "keep-alive, close"))
        #expect(r.mustClose)
        #expect(r.reasons.contains(.clientConnectionClose))
    }

    @Test func http10WithKeepAliveCapitalized() {
        #expect(!cleanup(Scenario.get("/path").version(.http10).header("connection", "Keep-Alive")).mustClose)
    }
}
