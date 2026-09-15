import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Shared file helpers.
///
/// `atomicWrite` is the single implementation used by every durable write in the SDK (`KStorage` for
/// identifiers, consent and the work-folder state files, `KSerializer` for batch files). Keeping one
/// copy keeps the guarantee uniform:
/// either the target file is fully replaced or it is left untouched, and a failure is always loud
/// (it throws) rather than being mistaken for a successful write.
///
/// **Nothing in here may trap or raise.** An analytics SDK does not get to take its host app down
/// over a full disk, so every failure leaves by `throw`, which the caller can catch. Two hazards are
/// deliberately designed out: Swift traps (out-of-range slicing, force-unwraps) are converted into
/// thrown errors up front, and `FileHandle`'s non-throwing methods are avoided entirely — they signal
/// I/O failure by raising an Objective-C `NSException`, which Swift `catch` cannot intercept and which
/// therefore terminates the process.
enum KFiles {

    /// Failures that originate here rather than in Foundation. Anything Foundation rejects propagates
    /// as the `CocoaError` it threw, which already carries the path and an underlying `errno`.
    enum KFilesError: Error {
        /// The destination path was empty.
        case emptyPath
        /// `length` fell outside the source array — see `atomicWrite(_:_:length:)`.
        case invalidLength(requested: Int, available: Int)
        /// The data was written but could not be moved into place. Carries the `rename(2)` `errno`.
        case renameFailed(path: String, code: Int32)
    }

    /// Writes `data[0, length)` to a sibling temporary file, fsyncs it, then renames it over `path`.
    /// `length` defaults to the whole array; pass it when the source is a `KBuffer`, whose backing
    /// array is longer than its valid prefix.
    static func atomicWrite(_ path: String, _ data: [UInt8], length: Int? = nil) throws {
        let count = length ?? data.count
        // Slicing with an out-of-range bound is a *trap*, not a Swift error: it would kill the host
        // app outright, past any `try`/`catch` the caller wrote. Check it here so a bad length is
        // something the caller can handle. `KBuffer` upholds this by construction; this guards the
        // day some other caller does not.
        guard count >= 0, count <= data.count else {
            throw KFilesError.invalidLength(requested: count, available: data.count)
        }
        try atomicWrite(path, Data(data[0..<count]))
    }

    /// Writes `payload` to a sibling temporary file, fsyncs it, then renames it over `path`.
    /// Throws if the data could not be put in place — callers decide whether that is worth logging or
    /// propagating, but nobody gets to mistake a failed write for a successful one.
    static func atomicWrite(_ path: String, _ payload: Data) throws {
        // `URL(fileURLWithPath:)` is documented as undefined for an empty path, and an empty path can
        // only be a caller bug. Reject it before it reaches Foundation.
        guard !path.isEmpty else { throw KFilesError.emptyPath }

        let tmp = path + ".tmp"
        do {
            // A *plain* write, deliberately not `.atomic`. It goes straight to the name we chose and
            // fsyncs before returning, which is the whole job. `.atomic` would have Foundation write
            // to a randomly-named sibling of its own (`<dest>.sb-<hex>-<rand>`) and rename that into
            // place — correct, but it leaves a differently-named orphan behind on every interrupted
            // write, and the name is an undocumented implementation detail we cannot recognise later.
            // Owning the temp name is what makes the leftovers recognisable and self-reclaiming: the
            // next write to this same path truncates the orphan instead of adding another one.
            try payload.write(to: URL(fileURLWithPath: tmp))
        } catch {
            // Never leave a partial temp behind: it counts against neither the batch list nor the
            // 50 MB accounting, but it still occupies the user's disk.
            try? FileManager.default.removeItem(atPath: tmp)
            throw error
        }

        // `rename(2)` swaps the new file over the old in a single step, so a reader either sees the
        // whole previous file or the whole new one. `FileManager.moveItem` cannot be used here: it
        // refuses to overwrite, forcing a delete-then-move whose gap leaves the destination *missing*.
        // Process death in that gap loses the previous contents outright — and for `Keewano_Ids` a
        // missing file means minting a fresh install id, orphaning that install's entire history.
        //
        // Pure C: it reports failure through the return value and cannot raise.
        if rename(tmp, path) != 0 {
            let code = errno  // read immediately; any later call may overwrite it
            try? FileManager.default.removeItem(atPath: tmp)
            throw KFilesError.renameFailed(path: path, code: code)
        }
    }
}
