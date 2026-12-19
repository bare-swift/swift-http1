// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

// swift run Fetch [uri]      (default http://127.0.0.1:8080/; the host must be an IP address)

import HTTP
import HTTPExamples

let target = CommandLine.arguments.dropFirst().first ?? "http://127.0.0.1:8080/"
let request = RequestHead(method: .get, uri: try URI(target))
let (head, body) = try await Client.fetch(request)
print(head.version, head.status.code, head.status.canonicalReason ?? "")
for (name, value) in head.headers { print("\(name.rawValue): \(value.description)") }
print()
print(String(decoding: body, as: UTF8.self), terminator: "")
