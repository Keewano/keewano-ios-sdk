import XCTest

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

@testable import KeewanoSDK

/// `KFiles.atomicWrite` is the funnel for every durable write in the SDK, so its failure modes are
/// the SDK's failure modes. These tests are mostly about what it must *not* do: no trap, no
/// Objective-C exception, nothing that escapes a caller's `catch`. A test that crashes the runner
/// rather than failing is the signal.
final class KFilesTest: XCTestCase {

    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        // Restore write permission first, or the cleanup itself fails.
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        try? FileManager.default.removeItem(at: dir)
    }

    private func path(_ name: String) -> String { dir.appendingPathComponent(name).path }

    // MARK: - Happy path

    func testWritesThePayloadAndLeavesNoTempBehind() throws {
        let p = path("ids")
        try KFiles.atomicWrite(p, Data("hello".utf8))

        XCTAssertEqual("hello", try String(contentsOfFile: p, encoding: .utf8))
        XCTAssertEqual(["ids"], try FileManager.default.contentsOfDirectory(atPath: dir.path))
    }

    func testReplacesAnExistingFileWholesale() throws {
        let p = path("ids")
        try KFiles.atomicWrite(p, Data("original-and-longer".utf8))
        try KFiles.atomicWrite(p, Data("short".utf8))

        // Not overwritten in place: no tail of the previous, longer contents survives.
        XCTAssertEqual("short", try String(contentsOfFile: p, encoding: .utf8))
    }

    func testWritesOnlyTheValidPrefixOfAByteArray() throws {
        let p = path("prefix")
        // A KBuffer's backing array is longer than its valid prefix; only the prefix may be written.
        try KFiles.atomicWrite(p, [1, 2, 3, 4, 5, 0, 0, 0], length: 5)

        XCTAssertEqual(Data([1, 2, 3, 4, 5]), try Data(contentsOf: URL(fileURLWithPath: p)))
    }

    func testWritingAnEmptyPayloadIsAllowed() throws {
        let p = path("empty")
        try KFiles.atomicWrite(p, Data())
        XCTAssertEqual(0, try Data(contentsOf: URL(fileURLWithPath: p)).count)
    }

    // MARK: - Failures must be catchable, never fatal

    /// An out-of-range `length` would trap on the slice. A trap is not catchable, so it must be
    /// converted into a thrown error before the slice happens.
    func testAnOutOfRangeLengthThrowsInsteadOfTrapping() {
        let p = path("bad-length")
        for length in [9, Int.max, -1, Int.min] {
            XCTAssertThrowsError(try KFiles.atomicWrite(p, [1, 2, 3], length: length), "length \(length)") {
                guard case KFiles.KFilesError.invalidLength = $0 else {
                    return XCTFail("expected .invalidLength, got \($0)")
                }
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: p), "a rejected write must create nothing")
    }

    func testAnEmptyPathThrows() {
        XCTAssertThrowsError(try KFiles.atomicWrite("", Data("x".utf8))) {
            guard case KFiles.KFilesError.emptyPath = $0 else { return XCTFail("expected .emptyPath, got \($0)") }
        }
    }

    func testWritingIntoAMissingDirectoryThrows() {
        XCTAssertThrowsError(try KFiles.atomicWrite("/no/such/dir/file", Data("x".utf8)))
    }

    /// A path that is itself a directory: Foundation must reject it rather than raise.
    func testWritingOverADirectoryThrows() throws {
        let p = path("subdir")
        try FileManager.default.createDirectory(atPath: p, withIntermediateDirectories: true)
        XCTAssertThrowsError(try KFiles.atomicWrite(p, Data("x".utf8)))
    }

    /// The failure that matters most in production: the disk or container is not writable.
    func testAnUnwritableDirectoryThrowsAndLeavesNothingBehind() throws {
        try XCTSkipIf(
            getuid() == 0,
            "root bypasses DAC permission checks, so the directory cannot be made unwritable")
        let p = path("locked")
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
        XCTAssertThrowsError(try KFiles.atomicWrite(p, Data("x".utf8)))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)

        XCTAssertEqual([], try FileManager.default.contentsOfDirectory(atPath: dir.path))
    }

    /// The guarantee the whole helper exists for: a failed write must not damage what was already
    /// there. The old delete-then-move sequence could leave the destination missing entirely.
    func testAFailedWriteLeavesThePreviousContentsIntact() throws {
        try XCTSkipIf(
            getuid() == 0,
            "root bypasses DAC permission checks, so the directory cannot be made unwritable")
        let p = path("ids")
        try KFiles.atomicWrite(p, Data("ORIGINAL".utf8))

        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
        XCTAssertThrowsError(try KFiles.atomicWrite(p, Data("REPLACEMENT".utf8)))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)

        XCTAssertEqual("ORIGINAL", try String(contentsOfFile: p, encoding: .utf8))
    }

    // MARK: - Leftovers

    /// The temp name is deterministic precisely so leftovers are self-reclaiming: a temp stranded by
    /// a previous process is truncated by the next write rather than accumulating beside it.
    func testAStrandedTempFromAPreviousProcessIsReclaimedNotAccumulated() throws {
        let p = path("ids")
        try Data(repeating: 0xFF, count: 4096).write(to: URL(fileURLWithPath: p + ".tmp"))

        try KFiles.atomicWrite(p, Data("fresh".utf8))

        XCTAssertEqual("fresh", try String(contentsOfFile: p, encoding: .utf8))
        XCTAssertEqual(
            ["ids"],
            try FileManager.default.contentsOfDirectory(atPath: dir.path),
            "the stranded temp must be consumed, not left beside the destination")
    }
}
