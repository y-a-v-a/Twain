// Searches over a string's UTF-8 bytes. Foundation's `range(of:options:)` bridges through
// NSString and takes tens of milliseconds per megabyte, which adds up for checks that run on
// every parse and every search keystroke; a byte scan is one to two orders faster.

extension String {
    /// Calls `body` with the string's UTF-8 bytes, copying only when the storage isn't already
    /// contiguous UTF-8 (a bridged NSString).
    public func withUTF8Bytes<Result>(_ body: (UnsafeBufferPointer<UInt8>) throws -> Result) rethrows -> Result {
        if let result = try utf8.withContiguousStorageIfAvailable(body) { return result }
        return try Array(utf8).withUnsafeBufferPointer(body)
    }

    /// Whether `needle` occurs in the string, comparing bytes and treating ASCII letters as
    /// equal regardless of case. `needle` must be ASCII.
    public func containsASCII(caseInsensitive needle: String) -> Bool {
        let folded = needle.utf8.map(ASCIISearch.folded)
        return withUTF8Bytes { ASCIISearch.firstMatch(of: folded, in: $0, from: 0) != nil }
    }
}

public enum ASCIISearch {
    /// `byte` with ASCII uppercase letters lowered; everything else unchanged.
    @inlinable public static func folded(_ byte: UInt8) -> UInt8 {
        byte &- 0x41 < 26 ? byte | 0x20 : byte
    }

    /// Whether `needle` sits at `position`. `needle` must already be folded.
    @inlinable public static func matches(
        _ needle: [UInt8],
        in bytes: UnsafeBufferPointer<UInt8>,
        at position: Int
    ) -> Bool {
        guard position + needle.count <= bytes.count else { return false }
        for offset in needle.indices where folded(bytes[position + offset]) != needle[offset] {
            return false
        }
        return true
    }

    /// Byte offset of the first occurrence of `needle` at or after `start`. `needle` must
    /// already be folded.
    public static func firstMatch(of needle: [UInt8], in bytes: UnsafeBufferPointer<UInt8>, from start: Int) -> Int? {
        guard let first = needle.first else { return nil }
        var position = start
        let last = bytes.count - needle.count
        while position <= last {
            if folded(bytes[position]) == first, matches(needle, in: bytes, at: position) {
                return position
            }
            position += 1
        }
        return nil
    }
}
