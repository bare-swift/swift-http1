// swift-tools-version: 6.4
// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

import PackageDescription

let package = Package(
    name: "swift-http1",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "HTTP1", targets: ["HTTP1"])
    ],
    dependencies: [
        .package(url: "https://github.com/bare-swift/swift-http.git", from: "0.1.0"),
        .package(url: "https://github.com/bare-swift/swift-httparse.git", from: "0.1.0"),
        .package(url: "https://github.com/bare-swift/swift-base64.git", from: "1.0.0"),
        .package(url: "https://github.com/swiftlang/swift-docc-plugin.git", from: "1.4.0")
    ],
    targets: [
        .target(
            name: "HTTP1",
            dependencies: [
                .product(name: "HTTP", package: "swift-http"),
                .product(name: "HTTPParse", package: "swift-httparse"),
                .product(name: "Base64", package: "swift-base64")
            ]
        ),
        .testTarget(
            name: "HTTP1Tests",
            dependencies: ["HTTP1"]
        )
    ]
)
