// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

/// Decodes `Transfer-Encoding: chunked` bodies. The crate's `Dechunker`.
enum Dechunker: Equatable, Sendable {
    case size
    case chunk(Int)
    case crLf
    case ending
    case trailer
    case ended

    /// The default for the crate's `SANITY_CHECK`: the longest accepted chunk-size line.
    static let defaultMaxSizeLineBytes = 20

    private struct Pos {
        var indexIn = 0
        var indexOut = 0
    }

    /// Decodes from `src` into `dst`, appending at most `maxOut` bytes.
    /// Returns (input consumed, output produced).
    mutating func parseInput(
        _ src: ArraySlice<UInt8>,
        into dst: inout [UInt8],
        maxOut: Int,
        maxSizeLine: Int = Dechunker.defaultMaxSizeLineBytes
    ) throws(HTTP1Error) -> (Int, Int) {
        var pos = Pos()
        while true {
            let more: Bool
            switch self {
            case .size: more = try readSize(src, &pos, maxSizeLine)
            case .chunk: more = readData(src, &dst, maxOut, &pos)
            case .crLf: more = try expectCRLF(src, &pos)
            case .ending: more = trailerOrEnded(src, &pos)
            case .trailer: more = trailer(src, &pos)
            case .ended: more = false
            }
            if !more { break }
        }
        return (pos.indexIn, pos.indexOut)
    }

    var isOnChunkBoundary: Bool { self == .size }
    var isEnded: Bool { self == .ended }
    var isEnding: Bool { self == .ending }

    var left: Int {
        if case .chunk(let l) = self { return l }
        return 0
    }

    private mutating func readSize(_ all: ArraySlice<UInt8>, _ pos: inout Pos, _ sanity: Int) throws(HTTP1Error) -> Bool {
        let src = all.dropFirst(pos.indexIn)
        guard let i = findCRLF(src) else {
            // Hardening (RFC-0048 D6): the crate waits for more input forever
            // here. A size line already longer than the limit can never be valid.
            if src.count > sanity + 1 { throw .chunkExpectedCrLf }
            return false
        }
        // Some sanity check for how long the chunk length is.
        if i > sanity { throw .chunkExpectedCrLf }
        let maybeMeta = src.prefix(100).firstIndex(of: UInt8(ascii: ";")).map { $0 - src.startIndex }
        let lenEnd = min(maybeMeta ?? (sanity + 1), i)
        let lenBytes = src.prefix(lenEnd)
        guard let text = String(validating: lenBytes, as: UTF8.self) else { throw .chunkLenNotASCII }
        let trimmed = text.utf8.drop(while: isASCIIWhitespace).reversed().drop(while: isASCIIWhitespace).reversed()
        guard let len = Self.parseHex(Array(trimmed)) else { throw .chunkLenNotANumber }
        pos.indexIn += i + 2
        self = len == 0 ? .ending : .chunk(len)
        return true
    }

    private static func parseHex(_ digits: [UInt8]) -> Int? {
        if digits.isEmpty { return nil }
        var n = 0
        for c in digits {
            let d: Int
            switch c {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): d = Int(c - UInt8(ascii: "0"))
            case UInt8(ascii: "a")...UInt8(ascii: "f"): d = Int(c - UInt8(ascii: "a")) + 10
            case UInt8(ascii: "A")...UInt8(ascii: "F"): d = Int(c - UInt8(ascii: "A")) + 10
            default: return nil
            }
            let (m, o1) = n.multipliedReportingOverflow(by: 16)
            let (s, o2) = m.addingReportingOverflow(d)
            if o1 || o2 { return nil }
            n = s
        }
        return n
    }

    private mutating func readData(_ all: ArraySlice<UInt8>, _ dst: inout [UInt8], _ maxOut: Int, _ pos: inout Pos) -> Bool {
        let src = all.dropFirst(pos.indexIn)
        guard case .chunk(var left) = self else { return false }
        // Read the smallest amount of input/output or length left of chunk.
        let toRead = min(src.count, maxOut - pos.indexOut, left)
        dst.append(contentsOf: src.prefix(toRead))
        pos.indexIn += toRead
        pos.indexOut += toRead
        left -= toRead
        self = left == 0 ? .crLf : .chunk(left)
        return toRead > 0
    }

    private mutating func expectCRLF(_ all: ArraySlice<UInt8>, _ pos: inout Pos) throws(HTTP1Error) -> Bool {
        let src = all.dropFirst(pos.indexIn)
        guard let i = findCRLF(src) else { return false }
        if i > 0 { throw .chunkExpectedCrLf }
        pos.indexIn += 2
        self = .size
        return false
    }

    private mutating func trailerOrEnded(_ all: ArraySlice<UInt8>, _ pos: inout Pos) -> Bool {
        let src = all.dropFirst(pos.indexIn)
        guard let i = findCRLF(src) else { return false }
        if i == 0 {
            pos.indexIn += 2
            self = .ended
        } else {
            // Non-crlf before.
            self = .trailer
        }
        return true
    }

    private mutating func trailer(_ all: ArraySlice<UInt8>, _ pos: inout Pos) -> Bool {
        let src = all.dropFirst(pos.indexIn)
        guard let i = findCRLF(src) else { return false }
        precondition(i > 0)
        // Advance the trailer, and 2 for the crlf.
        pos.indexIn += i + 2
        self = .ending
        return true
    }
}

func isASCIIWhitespace(_ b: UInt8) -> Bool {
    b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0B || b == 0x0C || b == 0x0D
}
