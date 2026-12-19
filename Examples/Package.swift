// swift-tools-version: 6.4
// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

// A server and a client built from swift-http1 and swift-net (RFC-0048 U3, U4).
// They show the state machine driving real sockets; they are not a framework and
// are not published.

import PackageDescription

let package = Package(
    name: "HTTP1Examples",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(path: ".."),
        .package(url: "https://github.com/bare-swift/swift-http.git", from: "0.1.0"),
        .package(url: "https://github.com/bare-swift/swift-net.git", from: "0.3.0"),
        .package(url: "https://github.com/bare-swift/swift-bytes.git", from: "1.0.0"),
        .package(url: "https://github.com/bare-swift/swift-httpdate.git", from: "0.1.0"),
        .package(url: "https://github.com/bare-swift/swift-signal.git", from: "0.1.0")
    ],
    targets: [
        .target(
            name: "HTTPExamples",
            dependencies: [
                .product(name: "HTTP1", package: "swift-http1"),
                .product(name: "HTTP", package: "swift-http"),
                .product(name: "Net", package: "swift-net"),
                .product(name: "Bytes", package: "swift-bytes"),
                .product(name: "HTTPDate", package: "swift-httpdate")
            ]
        ),
        .executableTarget(
            name: "Serve",
            dependencies: [
                "HTTPExamples",
                .product(name: "Net", package: "swift-net"),
                .product(name: "AsyncSignal", package: "swift-signal")
            ]
        ),
        .executableTarget(name: "Fetch", dependencies: ["HTTPExamples"]),
        .executableTarget(
            name: "ServeLoad",
            dependencies: [
                "HTTPExamples",
                .product(name: "Net", package: "swift-net"),
                .product(name: "Bytes", package: "swift-bytes")
            ]
        ),
        .testTarget(
            name: "HTTPExamplesTests",
            dependencies: [
                "HTTPExamples",
                .product(name: "HTTP", package: "swift-http"),
                .product(name: "Net", package: "swift-net"),
                .product(name: "Bytes", package: "swift-bytes"),
                .product(name: "HTTPDate", package: "swift-httpdate")
            ]
        )
    ]
)
