// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

// swift run Serve [port]
//   curl http://127.0.0.1:8080/
//   curl -H 'Transfer-Encoding: chunked' --data-binary 'hi' http://127.0.0.1:8080/echo

import HTTPExamples
import Net

let port = CommandLine.arguments.dropFirst().first.flatMap { UInt16($0) } ?? 8080
let listener = try TCPListener.bind(.v4(.loopback, port: port))
print("listening on http://\(try listener.localAddress)/")
await Server.serve(listener)
