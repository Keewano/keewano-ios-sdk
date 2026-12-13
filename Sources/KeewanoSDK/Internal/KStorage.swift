import Foundation

/// Durable install/user identifiers.
final class UserIdentifiers {
    var installId: KGuid
    var userId: KGuid
    init(installId: KGuid, userId: KGuid) {
        self.installId = installId
        self.userId = userId
    }
}

/// Small persistence layer for durable, cross-launch SDK state: the install/user identifiers, the
/// consent decision, the one-shot "reported pre-SDK registration" marker, and the two state files
/// that live in the dispatcher's work folder (the custom-event set and the QA test-user marker).
///
/// All writes are atomic (write-temp-then-rename via `KFiles.atomicWrite`) so a crash mid-write can
/// never corrupt state, and a write that fails is logged rather than silently discarded.
///
/// Nothing here is uploaded and nothing here is read by another platform, so each file uses whichever
/// platform-native encoding suits its shape: a binary property list for structured state, raw bytes or
/// UTF-8 text where a container would only add ceremony. Only `.kwub` batches have to satisfy an
/// external parser, and that format lives alone in `KSerializer`.
///
/// `baseDir` is a directory path; the platform layer supplies an Application Support directory.
final class KStorage {

    private let baseDir: String

    private var idsFile: String { path("Keewano_Ids") }
    private var consentFile: String { path("Keewano_UserConsent") }
    private var preSdkRegFile: String { path("Keewano_PreSDKReg") }
    private var lastExitFile: String { path("Keewano_LastExit") }

    // Each durable file gets its own lock: callers touch them from different threads (facade init,
    // the app thread via setUserId/consent, the MetricKit subscriber via the last-exit watermark).
    private let idsFileLock = NSLock()
    private let consentFileLock = NSLock()
    private let preSdkRegFileLock = NSLock()
    private let lastExitFileLock = NSLock()

    init(baseDir: String) {
        self.baseDir = baseDir
        try? FileManager.default.createDirectory(atPath: baseDir, withIntermediateDirectories: true)
    }

    /// Returns the durable install/user identifiers, minting them on first run.
    ///
    /// Returns **nil** when the file exists but cannot be read. That case must not mint a new install
    /// id: a transient I/O error would then permanently replace the install identity (and the user id
    /// with it), which downstream reads as a returning player vanishing and a phantom new install
    /// appearing, with nothing to correlate them. A nil return costs this launch's data; overwriting
    /// costs the install's entire history. It is the caller's responsibility to handle nil.
    func loadOrInitIdentifiers() -> UserIdentifiers? {
        idsFileLock.lock(); defer { idsFileLock.unlock() }

        if FileManager.default.fileExists(atPath: idsFile) {
            guard let bytes = readBytes(idsFile) else {
                KLog.error("Could not read the identifiers file; refusing to replace it.")
                return nil
            }
            if bytes.count >= 32 {
                return UserIdentifiers(
                    installId: KGuid.fromBytes(Array(bytes[0..<16])),
                    userId: KGuid.fromBytes(Array(bytes[16..<32]))
                )
            }
            // Readable but too short to hold an identity. atomicWrite makes this impossible in theory;
            // if it happens anyway there is nothing to preserve, so start over.
            KLog.warn("Identifiers file is \(bytes.count) bytes; treating this install as new.")
        }

        let minted = UserIdentifiers(installId: KGuid.newGuid(), userId: KGuid.empty)
        guard saveIdentifiersNoLock(minted) else {
            return nil
        }
        return minted
    }

    @discardableResult
    func saveIdentifiers(_ ids: UserIdentifiers) -> Bool {
        idsFileLock.lock(); defer { idsFileLock.unlock() }
        return saveIdentifiersNoLock(ids)
    }

    @discardableResult
    private func saveIdentifiersNoLock(_ ids: UserIdentifiers) -> Bool {
        var out = [UInt8](repeating: 0, count: 32)
        out.replaceSubrange(0..<16, with: ids.installId.toBytes())
        out.replaceSubrange(16..<32, with: ids.userId.toBytes())
        return write(idsFile, out, "identifiers")
    }

    /// Returns the persisted consent state, or nil if nothing has been persisted yet.
    func loadUserConsentState() -> UserConsentState? {
        consentFileLock.lock(); defer { consentFileLock.unlock() }
        guard let b = readBytes(consentFile), b.count >= 4 else { return nil }
        let ordinal = Int(b[0]) | (Int(b[1]) << 8) | (Int(b[2]) << 16) | (Int(b[3]) << 24)
        return UserConsentState.fromOrdinal(ordinal)
    }

    @discardableResult
    func saveUserConsentState(_ state: UserConsentState) -> Bool {
        consentFileLock.lock(); defer { consentFileLock.unlock() }
        let ordinal = state.ordinal
        let b: [UInt8] = [
            UInt8(ordinal & 0xFF),
            UInt8((ordinal >> 8) & 0xFF),
            UInt8((ordinal >> 16) & 0xFF),
            UInt8((ordinal >> 24) & 0xFF),
        ]
        // Logged, not swallowed: a silent failure here means we hold one decision in memory and a
        // different one on disk, with nothing recording the divergence.
        return write(consentFile, b, "consent state")
    }

    func hasPreSdkRegistrationBeenReported() -> Bool {
        preSdkRegFileLock.lock(); defer { preSdkRegFileLock.unlock() }
        return FileManager.default.fileExists(atPath: preSdkRegFile)
    }

    /// Returns true if the marker was persisted; false means the caller must not treat it as set.
    @discardableResult
    func markPreSdkRegistrationAsReported() -> Bool {
        preSdkRegFileLock.lock(); defer { preSdkRegFileLock.unlock() }
        return write(preSdkRegFile, [1], "pre-SDK marker")
    }

    /// Watermark (epoch millis) of the most recent process-exit already reported, so historical exits
    /// aren't re-reported each launch. Returns 0 if nothing has been recorded yet.
    func loadLastExitTimestamp() -> Int64 {
        lastExitFileLock.lock(); defer { lastExitFileLock.unlock() }
        guard let b = readBytes(lastExitFile), b.count >= 8 else { return 0 }
        var v: Int64 = 0
        for i in 0..<8 { v |= (Int64(b[i]) & 0xFF) << (i * 8) }
        return v
    }

    @discardableResult
    func saveLastExitTimestamp(_ timestampMillis: Int64) -> Bool {
        lastExitFileLock.lock(); defer { lastExitFileLock.unlock() }
        var b = [UInt8](repeating: 0, count: 8)
        let u = UInt64(bitPattern: timestampMillis)
        for i in 0..<8 { b[i] = UInt8((u >> (i * 8)) & 0xFF) }
        return write(lastExitFile, b, "last-exit watermark")
    }

    // MARK: - Work-folder state files

    // The two files below are addressed by full path and are `static` for that reason: they live in
    // the dispatcher's work folder (`<baseDir>/batches`), not in this instance's `baseDir`, and the
    // dispatcher touches them only at init and from its send thread — the per-file locks above would
    // guard nothing.
    //
    // Every load path degrades to "no saved state" rather than failing, and that is affordable: the
    // cost is one re-registration of the custom-event set, or a QA device's uploads rejoining the
    // production stream. No user data rides on either of them.

    /// On-disk record for the custom-event set. Deliberately a separate type from `CustomEventSet` so
    /// that refactoring the in-memory type cannot silently change the file format.
    private struct CustomEventSetRecord: Codable {
        static let currentFormatVersion: UInt8 = 1

        let formatVersion: UInt8
        let version: UInt32
        let eventCount: UInt16
        /// `Data`, not `[UInt8]`: a binary plist stores this as one byte blob, where an array of
        /// `UInt8` would become one plist integer per byte.
        let gzipData: Data
    }

    /// Persists a custom-event definition set. Best-effort — if it fails, or if the format version
    /// moves on, the set is simply rebuilt and re-persisted from the app's own definitions next launch.
    static func saveCustomEventSetToFile(_ filename: String, _ set: CustomEventSet) {
        let record = CustomEventSetRecord(
            formatVersion: CustomEventSetRecord.currentFormatVersion,
            version: set.version,
            eventCount: set.eventCount,
            gzipData: Data(set.gzipData)
        )
        do {
            try KFiles.atomicWrite(filename, try binaryPlistEncoder().encode(record))
        } catch {
            KLog.error("Failed to persist the custom-event set: \(error)")
        }
    }

    /// Loads a custom-event definition set, or nil if it is missing, unreadable or a format we no
    /// longer recognise.
    static func loadCustomEventSetFromFile(_ filename: String) -> CustomEventSet? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: filename)),
            let record = try? PropertyListDecoder().decode(CustomEventSetRecord.self, from: data),
            record.formatVersion == CustomEventSetRecord.currentFormatVersion
        else { return nil }
        return CustomEventSet(
            version: record.version,
            eventCount: record.eventCount,
            gzipData: [UInt8](record.gzipData)
        )
    }

    /// Loads the QA tester name, or nil when this install is not marked as a test user.
    ///
    /// Plain UTF-8 text rather than a property list: it is one string, a container would only add
    /// bytes, and being able to `cat` the file is genuinely useful when working out why a QA device's
    /// data is or is not landing in the test stream.
    ///
    /// Surrounding whitespace is trimmed and a blank file reads as nil. The name becomes the
    /// `K-Tester` header on every upload, so a zero-byte file left behind by a full disk — or a
    /// stray newline from someone editing this very inspectable file by hand — must not turn into an
    /// empty header that rides along forever. `markAsTestUser` applies the same blank rule at the API.
    static func loadTestUserName(_ filename: String) -> String? {
        guard let raw = try? String(contentsOfFile: filename, encoding: .utf8) else { return nil }
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    /// Persists the QA tester name. Called from the send thread's deferred-write pass, never from the
    /// reporting thread.
    static func saveTestUserName(_ filename: String, _ name: String) {
        do {
            try KFiles.atomicWrite(filename, Data(name.utf8))
        } catch {
            KLog.error("Failed to persist the test-user name: \(error)")
        }
    }

    /// Binary rather than XML: smaller, quicker to parse, and no human ever reads these files.
    private static func binaryPlistEncoder() -> PropertyListEncoder {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return encoder
    }

    // MARK: - Helpers

    private func path(_ name: String) -> String {
        (baseDir as NSString).appendingPathComponent(name)
    }

    private func readBytes(_ file: String) -> [UInt8]? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: file)) else { return nil }
        return [UInt8](data)
    }

    /// Atomic write that reports failure instead of hiding it. Returns true on success.
    @discardableResult
    private func write(_ file: String, _ data: [UInt8], _ what: String) -> Bool {
        do {
            try KFiles.atomicWrite(file, data)
            return true
        } catch {
            KLog.error("Failed to persist the \(what): \(error)")
            return false
        }
    }
}
