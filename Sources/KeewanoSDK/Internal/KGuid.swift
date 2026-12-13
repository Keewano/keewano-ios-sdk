import Foundation

/// Byte-compatible reimplementation of a .NET `System.Guid`.
///
/// The Keewano backend receives GUIDs in two forms:
///  - as the 16 raw bytes written into the `.kwub` batch file (via `Guid.TryWriteBytes`), and
///  - as the canonical dashed string in HTTP headers (via `Guid.ToString("D")`).
///
/// .NET stores a GUID as `{int32 a, int16 b, int16 c, byte d..k}`. `TryWriteBytes` emits `a`, `b`
/// and `c` little-endian followed by `d..k` verbatim. We store exactly those 16 "wire" bytes and
/// reproduce both the file layout and the string formatting from them.
/// `Sendable` is verified, not asserted: the single stored property is a `let` of a value type, so
/// the compiler checks that `KGuid.empty` really is safe to share. Adding a `var` here later will
/// fail to build rather than quietly becoming a data race.
final class KGuid: Equatable, CustomStringConvertible, Sendable {

    /// The 16 raw bytes exactly as .NET's `Guid.TryWriteBytes` would produce them.
    private let wire: [UInt8]

    private init(wire: [UInt8]) {
        self.wire = wire
    }

    /// The 16 raw bytes exactly as .NET's `Guid.TryWriteBytes` would produce them.
    func toBytes() -> [UInt8] { wire }

    /// Matches `Guid.ToString("D")`: `xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx`, lower-case.
    var description: String {
        let a = UInt32(wire[0]) | (UInt32(wire[1]) << 8) | (UInt32(wire[2]) << 16) | (UInt32(wire[3]) << 24)
        let b = UInt32(wire[4]) | (UInt32(wire[5]) << 8)
        let c = UInt32(wire[6]) | (UInt32(wire[7]) << 8)

        var s = ""
        s += KGuid.hex8(a) + "-"
        s += KGuid.hex4(b) + "-"
        s += KGuid.hex4(c) + "-"
        s += KGuid.hex2(wire[8]) + KGuid.hex2(wire[9]) + "-"
        for i in 10...15 { s += KGuid.hex2(wire[i]) }
        return s
    }

    /// The 16 wire bytes as 32 lower-case hex digits, no dashes. Names an install id inside a local
    /// batch file name (see `KBatchQueue.filename`), in the same form as the Android SDK.
    var wireHex: String { wire.map(KGuid.hex2).joined() }

    static func == (lhs: KGuid, rhs: KGuid) -> Bool { lhs.wire == rhs.wire }

    // MARK: - Factories

    static let empty = KGuid(wire: [UInt8](repeating: 0, count: 16))

    /// Equivalent to `Guid.NewGuid()` for our purposes: 16 random bytes.
    /// A cryptographically random RFC 4122 version-4 UUID, byte- and string-identical to what .NET's
    /// `Guid.NewGuid()` produces: 122 random bits with the version nibble set to `4` and the variant
    /// bits set to `10`.
    ///
    /// The version/variant bits live at non-obvious offsets in `wire`. .NET stores the GUID
    /// mixed-endian: `Data3` (the 3rd string group, which carries the version nibble) is
    /// little-endian, so its high byte — and thus the version nibble — is at `wire[7]`, not the
    /// `wire[6]` a naive reading of the RFC's big-endian layout would suggest. The variant lives in
    /// the `Data4` region, which .NET stores verbatim, so it stays at `wire[8]`.
    static func newGuid() -> KGuid {
        var rng = SystemRandomNumberGenerator()
        var bytes = [UInt8](repeating: 0, count: 16)
        for i in 0..<16 { bytes[i] = UInt8.random(in: 0...255, using: &rng) }
        bytes[7] = (bytes[7] & 0x0F) | 0x40  // version = 4
        bytes[8] = (bytes[8] & 0x3F) | 0x80  // variant = 10xx
        return KGuid(wire: bytes)
    }

    /// Reproduces the mapping `new Guid(0, 0, 0, b0, b1, ..., b7)` where `b0` is the least-significant
    /// byte. The first 8 wire bytes are therefore zero and the last 8 hold `uid` little-endian.
    static func fromUInt64(_ uid: UInt64) -> KGuid {
        var bytes = [UInt8](repeating: 0, count: 16)
        for i in 0..<8 {
            bytes[8 + i] = UInt8((uid >> (i * 8)) & 0xFF)
        }
        return KGuid(wire: bytes)
    }

    /// Reconstructs a `KGuid` from previously persisted wire bytes.
    static func fromBytes(_ bytes: [UInt8]) -> KGuid {
        precondition(bytes.count == 16, "GUID must be 16 bytes, was \(bytes.count)")
        return KGuid(wire: bytes)
    }

    /// Inverse of `wireHex`. Nil unless `hex` is exactly 32 hex digits — it is parsed from file names
    /// on disk, so anything else is someone else's file, not an error.
    static func fromWireHex(_ hex: String) -> KGuid? {
        let digits = Array(hex.utf8)
        guard digits.count == 32 else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(16)
        for i in stride(from: 0, to: 32, by: 2) {
            guard let hi = hexValue(digits[i]), let lo = hexValue(digits[i + 1]) else { return nil }
            bytes.append(hi << 4 | lo)
        }
        return KGuid(wire: bytes)
    }

    // MARK: - Hex helpers

    private static let hexChars = Array("0123456789abcdef")

    private static func hex2(_ b: UInt8) -> String {
        let v = Int(b)
        return String([hexChars[v >> 4], hexChars[v & 0xF]])
    }

    private static func hexValue(_ c: UInt8) -> UInt8? {
        switch c {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return c - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): return c - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): return c - UInt8(ascii: "A") + 10
        default: return nil
        }
    }

    private static func hex4(_ v: UInt32) -> String {
        var chars = [Character]()
        for shift in [12, 8, 4, 0] { chars.append(hexChars[Int((v >> shift) & 0xF)]) }
        return String(chars)
    }

    private static func hex8(_ v: UInt32) -> String {
        var chars = [Character]()
        for shift in [28, 24, 20, 16, 12, 8, 4, 0] { chars.append(hexChars[Int((v >> shift) & 0xF)]) }
        return String(chars)
    }
}
