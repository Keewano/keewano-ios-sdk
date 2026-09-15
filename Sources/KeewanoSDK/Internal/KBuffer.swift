import Foundation

/// A growable little-endian byte buffer that reproduces the exact wire encoding of C#'s
/// `System.IO.BinaryWriter` as used by the Keewano backend. Every event parameter in a Keewano
/// batch is serialized through these primitives, so the encoding must match byte-for-byte or the
/// backend cannot parse the data.
final class KBuffer {

    /// Backing store. Valid bytes are `[0, length)`; capacity may exceed `length`.
    private(set) var buffer: [UInt8]

    private(set) var length: Int = 0

    init(initialCapacity: Int = 256) {
        buffer = [UInt8](repeating: 0, count: Swift.max(1, initialCapacity))
    }

    /// Direct access to the backing array (valid for `[0, length)`); avoids copies on the hot path.
    func rawBuffer() -> [UInt8] { buffer }

    func setLength(_ newLength: Int) {
        precondition(newLength >= 0 && newLength <= length, "setLength only supports shrinking within bounds")
        length = newLength
    }

    func toByteArray() -> [UInt8] { Array(buffer[0..<length]) }

    /// Largest array we will attempt; keeps the growth loop away from `Int` overflow.
    private static let maxCapacity = Int.max - 8

    private func ensure(_ extra: Int) {
        let (required, overflow) = length.addingReportingOverflow(extra)
        // Only reachable via a size no allocation could satisfy; fail with a clear message instead of
        // trapping on the overflow or spinning forever in the doubling loop below. (The public API
        // caps every string/item length, so in practice this is unreachable.)
        precondition(extra >= 0 && !overflow, "KBuffer size overflow: \(length) + \(extra)")
        if required <= buffer.count { return }
        // Double until it fits, but stop before doubling would overflow.
        var newSize = buffer.count
        while newSize < required {
            if newSize > Self.maxCapacity / 2 { newSize = Self.maxCapacity; break }
            newSize *= 2
        }
        precondition(newSize >= required, "KBuffer cannot grow to \(required) bytes")
        buffer.append(contentsOf: repeatElement(0, count: newSize - buffer.count))
    }

    // MARK: - Primitive writers, all little-endian to match BinaryWriter.

    func writeRawByte(_ value: UInt8) {
        ensure(1)
        buffer[length] = value
        length += 1
    }

    func writeBytes(_ src: [UInt8], _ offset: Int, _ count: Int) {
        guard count > 0 else { return }
        ensure(count)
        buffer.replaceSubrange(length..<(length + count), with: src[offset..<(offset + count)])
        length += count
    }

    func writeBytes(_ src: [UInt8]) { writeBytes(src, 0, src.count) }

    /// `BinaryWriter.Write(int)` — 4 bytes little-endian.
    func writeInt32(_ value: Int32) {
        let v = UInt32(bitPattern: value)
        ensure(4)
        buffer[length] = UInt8(v & 0xFF)
        buffer[length + 1] = UInt8((v >> 8) & 0xFF)
        buffer[length + 2] = UInt8((v >> 16) & 0xFF)
        buffer[length + 3] = UInt8((v >> 24) & 0xFF)
        length += 4
    }

    /// `BinaryWriter.Write(uint)` — 4 bytes little-endian.
    func writeUInt32(_ value: UInt32) { writeInt32(Int32(bitPattern: value)) }

    /// `BinaryWriter.Write(ushort)` — 2 bytes little-endian.
    func writeUInt16(_ value: UInt16) {
        ensure(2)
        buffer[length] = UInt8(value & 0xFF)
        buffer[length + 1] = UInt8((value >> 8) & 0xFF)
        length += 2
    }

    /// `BinaryWriter.Write(float)` — 4 bytes IEEE-754 little-endian.
    func writeFloat(_ value: Float) { writeUInt32(value.bitPattern) }

    /// `BinaryWriter.Write(string)`: a length-prefixed UTF-8 string where the byte length is written
    /// as a 7-bit-encoded (LEB128) unsigned integer, followed by the UTF-8 bytes.
    func writeString(_ value: String) {
        let utf8 = Array(value.utf8)
        write7BitEncodedInt(utf8.count)
        writeBytes(utf8)
    }

    private func write7BitEncodedInt(_ value: Int) {
        var v = UInt(bitPattern: value)
        while v >= 0x80 {
            writeRawByte(UInt8((v & 0x7F) | 0x80))
            v >>= 7
        }
        writeRawByte(UInt8(v))
    }

    /// Copies `[0, length)` into a `Data`. Used when flushing the batch body to disk or the network.
    func toData() -> Data { Data(buffer[0..<length]) }
}
