import Foundation

/// Parses a canonical dashed GUID string (`xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx`) into a `KGuid` whose
/// wire bytes reproduce that exact string via `KGuid.description`. This is the inverse of the .NET
/// `Guid.ToString("D")` formatting: the first three groups are little-endian, the last two verbatim.
func kguidFromString(_ value: String) -> KGuid {
    let hex = Array(value.replacingOccurrences(of: "-", with: ""))
    precondition(hex.count == 32, "Invalid GUID string: \(value)")
    var raw = [UInt8](repeating: 0, count: 16)
    for i in 0..<16 {
        raw[i] = UInt8((hexDigit(hex[i * 2]) << 4) | hexDigit(hex[i * 2 + 1]))
    }
    // raw is in display order: a(4) b(2) c(2) d e f g h i j k. Convert first three groups to LE.
    var wire = [UInt8](repeating: 0, count: 16)
    wire[0] = raw[3]; wire[1] = raw[2]; wire[2] = raw[1]; wire[3] = raw[0]
    wire[4] = raw[5]; wire[5] = raw[4]
    wire[6] = raw[7]; wire[7] = raw[6]
    for i in 8..<16 { wire[i] = raw[i] }
    return KGuid.fromBytes(wire)
}

/// Non-trapping variant of `kguidFromString`, returning nil instead of failing a precondition.
///
/// The public `setUserId(_ uid: String)` takes a string straight from the host app, so a malformed id
/// must be reported and ignored — never allowed to trap the app's process.
func kguidFromStringOrNil(_ value: String) -> KGuid? {
    let hex = Array(value.replacingOccurrences(of: "-", with: ""))
    guard hex.count == 32 else { return nil }
    for c in hex where hexDigitOrNil(c) == nil { return nil }
    return kguidFromString(value)
}

private func hexDigitOrNil(_ c: Character) -> Int? {
    switch c {
    case "0"..."9", "a"..."f", "A"..."F": return hexDigit(c)
    default: return nil
    }
}

private func hexDigit(_ c: Character) -> Int {
    switch c {
    case "0"..."9": return Int(c.asciiValue! - Character("0").asciiValue!)
    case "a"..."f": return Int(c.asciiValue! - Character("a").asciiValue!) + 10
    case "A"..."F": return Int(c.asciiValue! - Character("A").asciiValue!) + 10
    default: preconditionFailure("Invalid hex digit: \(c)")
    }
}
