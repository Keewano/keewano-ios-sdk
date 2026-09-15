import Foundation

/// Reads and writes the on-disk `.kwub` batch format, and nothing else.
///
/// The layout below is fixed by the Keewano backend, which parses these files, so every field is
/// little-endian and byte-compatible with C#'s `BinaryWriter`. That constraint is the whole reason
/// this type exists — the SDK's other durable files answer to no external parser and use a platform
/// property list instead (see `KStorage`). Keep it that way: anything added here should be something
/// the backend reads.
///
/// ```
/// int32   fourCC  = 0x57554242
/// uint32  version = 2
/// byte[16] userId          (.NET Guid wire bytes)
/// byte[16] dataSessionId   (.NET Guid wire bytes)
/// int32   batchNum
/// uint32  batchStartTime
/// uint32  batchEndTime
/// int32   dataLength
/// byte[]  data             (serialized events)
/// uint32  customEventsVersion
/// ```
enum KSerializer {
    static let CURRENT_BATCH_VERSION: UInt32 = 2
    private static let BATCH_FOURCC: Int32 = 0x57554242  // "KWUB"

    /// Serializes `batch` to `filename`. Returns the number of bytes written, or 0 on failure.
    @discardableResult
    static func saveToFile(_ batch: KBatch, _ filename: String) -> Int {
        do {
            let out = KBuffer(initialCapacity: batch.data.length + 64)
            out.writeInt32(BATCH_FOURCC)
            out.writeUInt32(CURRENT_BATCH_VERSION)
            out.writeBytes(batch.userId.toBytes())
            out.writeBytes(batch.dataSessionId.toBytes())
            out.writeInt32(batch.batchNum)
            out.writeUInt32(batch.batchStartTime)
            out.writeUInt32(batch.batchEndTime)
            out.writeInt32(Int32(batch.data.length))
            out.writeBytes(batch.data.rawBuffer(), 0, batch.data.length)
            out.writeUInt32(batch.customEventsVersion)

            try atomicWrite(filename, out.rawBuffer(), out.length)
            return out.length
        } catch {
            // Nothing we can do if the write fails; drop the batch.
            return 0
        }
    }

    /// Loads a batch file into `dst`. Returns the number of bytes read, or -1 on failure.
    @discardableResult
    static func loadFromFile(_ filename: String, _ dst: KBatch) -> Int {
        do {
            let bytes = [UInt8](try Data(contentsOf: URL(fileURLWithPath: filename)))
            let r = LEReader(bytes)

            if try r.readInt32() != BATCH_FOURCC { return -1 }
            let version = try r.readUInt32()
            // Only version 2 has ever been written to disk: `saveToFile` always stamps
            // CURRENT_BATCH_VERSION.
            if version != CURRENT_BATCH_VERSION { return -1 }

            dst.batchVersion = version
            dst.userId = KGuid.fromBytes(try r.readBytes(16))
            dst.dataSessionId = KGuid.fromBytes(try r.readBytes(16))
            dst.batchNum = try r.readInt32()
            dst.batchStartTime = try r.readUInt32()
            dst.batchEndTime = try r.readUInt32()

            let dataSize = Int(try r.readInt32())
            dst.data.setLength(0)
            dst.data.writeBytes(try r.readBytes(dataSize))

            dst.customEventsVersion = try r.readUInt32()
            return r.position
        } catch {
            return -1
        }
    }

    /// Delegates to the one shared implementation so every durable write behaves identically.
    private static func atomicWrite(_ filename: String, _ data: [UInt8], _ length: Int) throws {
        try KFiles.atomicWrite(filename, data, length: length)
    }

    /// Little-endian reader mirroring C#'s BinaryReader for the fixed-width fields we persist.
    private final class LEReader {
        private let bytes: [UInt8]
        private(set) var position = 0

        init(_ bytes: [UInt8]) { self.bytes = bytes }

        // `count` reaches here from the file's own `dataLength` field, which is a signed int32 — so a
        // corrupt file can ask for a negative read. That check must come FIRST: a negative count makes
        // `position + count` *smaller* than `bytes.count`, so the EOF test waves it through, and the
        // range below is then malformed and traps. Keep the order.
        func readBytes(_ count: Int) throws -> [UInt8] {
            if count < 0 { throw KError.io("negative count") }
            if position + count > bytes.count { throw KError.eof }
            let out = Array(bytes[position..<(position + count)])
            position += count
            return out
        }

        func readInt32() throws -> Int32 {
            if position + 4 > bytes.count { throw KError.eof }
            let v =
                UInt32(bytes[position])
                | (UInt32(bytes[position + 1]) << 8)
                | (UInt32(bytes[position + 2]) << 16)
                | (UInt32(bytes[position + 3]) << 24)
            position += 4
            return Int32(bitPattern: v)
        }

        func readUInt32() throws -> UInt32 {
            UInt32(bitPattern: try readInt32())
        }
    }
}

/// Internal error type for the serializer's file/format failures.
enum KError: Error {
    case eof
    case io(String)
}
