import Foundation

/// The batch files waiting to be uploaded, oldest first, and the folder they live in.
///
/// Owns `lock`, which guards the pending list and the batch numbering. `persistSlices` and
/// `persistDropMarker` write their files without it held; the cap enforcement (`reduceStorageSize`)
/// and `purge` touch files under it. Writes that allocate batch numbers (`persistSlices`,
/// `persistDropMarker`) must not run concurrently with each other; the caller serializes them.
///
/// `@unchecked Sendable`: `pending`, `nextBatchNum` and `loaded` are touched only under `lock`, and
/// `folder` is immutable. A `PendingBatchInfo`'s `size` is also rewritten without `lock`, by
/// `replaceWithDropMarker` from the uploader. That is safe because the uploader works on a snapshot
/// taken after the first `loadIfNeeded`, and every later cap enforcement runs on the send thread too.
final class KBatchQueue: @unchecked Sendable {

    static let DISK_USAGE_LIMIT = 50 * 1024 * 1024  // 50 MB
    private static let BATCH_DROP_THRESHOLD = 70

    private let lock = NSLock()
    private let pending = PendingList()
    private var nextBatchNum = 0
    private var loaded = false
    private let folder: String

    init(folder: String) {
        self.folder = folder
    }

    /// Reads the queue off disk the first time it is needed, then enforces the disk cap. Idempotent,
    /// so later calls are a bare lock acquire.
    func loadIfNeeded() {
        lock.lock(); defer { lock.unlock() }
        if loaded { return }
        loaded = true
        for info in Self.scan(folder).items { pending.add(info) }
        // Seed the counter past anything already on disk. Starting from 0 each launch let a new batch
        // land on the same `<batchEndTime>_<batchNum>.kwub` filename as a leftover from a previous
        // process and silently overwrite it — a window that opens exactly during a crash loop, when
        // the unsent file holds the crash being diagnosed.
        nextBatchNum = Int((pending.items.map { Int($0.batchNum) }.max() ?? -1) + 1)
        reduceStorageSize(Self.DISK_USAGE_LIMIT)
    }

    var isEmpty: Bool {
        lock.lock(); defer { lock.unlock() }
        return pending.isEmpty
    }

    var count: Int {
        lock.lock(); defer { lock.unlock() }
        return pending.count
    }

    /// Up to `max` batches from the head of the queue, oldest first.
    func head(_ max: Int) -> [PendingBatchInfo] {
        lock.lock(); defer { lock.unlock() }
        return Array(pending.items[0..<min(max, pending.count)])
    }

    /// Drops `n` batches from the head of the queue.
    func removeHead(_ n: Int) {
        lock.lock(); defer { lock.unlock() }
        // `min` guards the one case where the list can shrink underneath us: a consent withdrawal
        // on another thread purges the whole queue mid-cycle.
        for _ in 0..<min(n, pending.count) { pending.removeFirst() }
    }

    /// Deletes every batch file still on disk. Used when consent is denied/withdrawn.
    func purge() {
        lock.lock(); defer { lock.unlock() }
        for info in pending.items { delete(info) }
        pending.removeAll()
    }

    /// Collapses the oldest batches into BATCH_DROPPED markers until the queue fits the disk cap, and
    /// reports whether it is still over it.
    func isOverDiskCap() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return reduceStorageSize(Self.DISK_USAGE_LIMIT) >= Self.DISK_USAGE_LIMIT
    }

    /// Splits `batch` on its cut points into self-contained sub-batches on disk and queues them. The
    /// file writes happen without `lock` held; only the numbering and the queue append take it.
    func persistSlices(of batch: KBatch) {
        lock.lock(); var nextNum = nextBatchNum; lock.unlock()

        var persisted = [PendingBatchInfo]()
        let subBatch = KBatch(installId: batch.installId, userId: batch.userId, dataSessionId: batch.dataSessionId)
        subBatch.customEventsVersion = batch.customEventsVersion

        var lastReadPos = 0
        var sliceStart = batch.batchStartTime
        let dataBuff = batch.data.rawBuffer()

        for cut in batch.cutPositions {
            let dataSize = cut.pos - lastReadPos
            subBatch.data.setLength(0)
            subBatch.batchNum = Int32(nextNum); nextNum += 1
            subBatch.batchStartTime = sliceStart
            subBatch.batchEndTime = UInt32(truncatingIfNeeded: cut.lastEventTime)
            subBatch.data.writeBytes(dataBuff, lastReadPos, dataSize)

            let written = KSerializer.saveToFile(subBatch, filename(subBatch))
            persisted.append(PendingBatchInfo(subBatch, size: written))

            lastReadPos = cut.pos
            sliceStart = UInt32(truncatingIfNeeded: cut.lastEventTime)
        }

        let remaining = batch.data.length - lastReadPos
        if remaining > 0 {
            subBatch.data.setLength(0)
            subBatch.batchNum = Int32(nextNum); nextNum += 1
            subBatch.batchStartTime = sliceStart
            subBatch.batchEndTime = batch.batchEndTime
            subBatch.data.writeBytes(dataBuff, lastReadPos, remaining)

            let written = KSerializer.saveToFile(subBatch, filename(subBatch))
            persisted.append(PendingBatchInfo(subBatch, size: written))
        }

        lock.lock()
        for p in persisted { pending.add(p) }
        // Safe to overwrite: `nextBatchNum` cannot have moved since it was read above, because the
        // callers that allocate numbers are serialized (see the type's doc comment).
        nextBatchNum = nextNum
        lock.unlock()
    }

    /// Queues a single BATCH_DROPPED marker in place of `batch` (we are over the disk cap).
    func persistDropMarker(for batch: KBatch) {
        lock.lock(); let num = nextBatchNum; nextBatchNum += 1; lock.unlock()

        let reduced = KBatch(installId: batch.installId, userId: batch.userId, dataSessionId: batch.dataSessionId)
        reduced.batchStartTime = batch.batchStartTime
        reduced.batchEndTime = batch.batchEndTime
        reduced.customEventsVersion = batch.customEventsVersion
        reduced.batchNum = Int32(num)

        reduced.data.writeEventId(Int64(reduced.batchStartTime), KEvents.BATCH_DROPPED)
        reduced.data.writeUInt32(UInt32(truncatingIfNeeded: KBatchDropReason.TOO_MANY_UNSENT_EVENTS))

        let written = KSerializer.saveToFile(reduced, filename(reduced))
        lock.lock()
        pending.add(PendingBatchInfo(reduced, size: written))
        lock.unlock()
    }

    /// Reads `info`'s batch file into `batch`. False if it is unparseable or already gone.
    func load(_ info: PendingBatchInfo, into batch: KBatch) -> Bool {
        KSerializer.loadFromFile(filename(info), batch) >= 0
    }

    func delete(_ info: PendingBatchInfo) {
        try? FileManager.default.removeItem(atPath: filename(info))
    }

    /// Rewrites `info`'s batch file in place as a single BATCH_DROPPED marker, keeping its slot in the
    /// queue — so the gap is reported to the backend rather than the batches just stopping. The
    /// batch's identity (ids, batch number, time span) is preserved; only the events are replaced.
    /// Returns the marker's size on disk, or -1 if the file could not be read.
    @discardableResult
    func replaceWithDropMarker(_ info: PendingBatchInfo, _ reason: Int64) -> Int {
        let path = filename(info)
        let marker = KBatch(installId: KGuid.empty, userId: KGuid.empty, dataSessionId: KGuid.empty)
        if KSerializer.loadFromFile(path, marker) < 0 { return -1 }

        marker.data.setLength(0)
        marker.data.writeEventId(Int64(marker.batchStartTime), KEvents.BATCH_DROPPED)
        marker.data.writeUInt32(UInt32(truncatingIfNeeded: reason))

        let newSize = KSerializer.saveToFile(marker, path)
        info.size = newSize
        return newSize
    }

    /// Batches written by SDK versions before `resetState` are named `<end>_<num>.kwub`, without the
    /// install id. They can only be the current identity's, so at init they are renamed to carry it,
    /// once, before anything else touches the folder. A failed rename leaves the file for the next
    /// launch to retry.
    static func addInstallIdToLegacyBatchNames(in folder: String, installId: KGuid) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder) else { return }
        for name in names where name.hasSuffix(".kwub") {
            let parts = name.dropLast(".kwub".count).split(separator: "_")
            guard parts.count == 2 else { continue }
            let target = "\(folder)/\(parts[0])_\(parts[1])_\(installId.wireHex).kwub"
            // `rename(2)`, as in `KFiles.atomicWrite`: the batch is under one name or the other at
            // every instant, and a file already at the new name is replaced. `FileManager.moveItem`
            // refuses to overwrite, so it would leave the legacy file under a name the loader ignores,
            // never uploaded and never reclaimed. Pure C: it reports failure and cannot raise.
            if rename("\(folder)/\(name)", target) != 0 {
                KLog.error("Could not add the install id to the name of batch \(name) (errno \(errno)).")
            }
        }
    }

    // MARK: - Private

    /// Collapses oldest batches into BATCH_DROPPED markers until under `topLimit`. Caller holds `lock`.
    @discardableResult
    private func reduceStorageSize(_ topLimit: Int) -> Int {
        var total = 0
        for info in pending.items { total += info.size }
        if total <= topLimit { return total }

        var i = 0
        while total > topLimit && i < pending.count {
            let info = pending[i]
            if info.size > Self.BATCH_DROP_THRESHOLD {
                let before = info.size
                let newSize = replaceWithDropMarker(info, KBatchDropReason.TOO_MANY_UNSENT_EVENTS)
                if newSize >= 0 { total += newSize - before }
            }
            i += 1
        }
        return total
    }

    /// Batches are `<batchEndTime>_<batchNum>_<installIdHex>.kwub`. The install id is in the name
    /// because the `.kwub` frame has no field for it, and a batch must upload under the identity it was
    /// collected under even after a `resetState`. Local-only naming, not part of the wire format.
    private func filename(_ batch: KBatch) -> String {
        filename(batch.batchEndTime, batch.batchNum, batch.installId)
    }
    private func filename(_ info: PendingBatchInfo) -> String {
        filename(info.batchEndTime, info.batchNum, info.installId)
    }
    private func filename(_ batchEndTime: UInt32, _ batchNum: Int32, _ installId: KGuid) -> String {
        "\(folder)/\(batchEndTime)_\(batchNum)_\(installId.wireHex).kwub"
    }
    /// Lists the batch files in `folder`, oldest first, each with the install id from its name.
    private static func scan(_ folder: String) -> PendingList {
        let list = PendingList()
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: folder) else { return list }
        for name in names where name.hasSuffix(".kwub") {
            let parts = name.dropLast(".kwub".count).split(separator: "_")
            guard parts.count == 3,
                let timestamp = UInt32(parts[0]),
                let num = Int32(parts[1]),
                let installId = KGuid.fromWireHex(String(parts[2]))
            else { continue }
            var size = 0
            if let attrs = try? fm.attributesOfItem(atPath: "\(folder)/\(name)"), let n = attrs[.size] as? Int {
                size = n
            }
            list.add(PendingBatchInfo(timestamp, num, installId, size: size))
        }
        list.sort()
        return list
    }
}

/// Metadata for one persisted `.kwub` batch on disk.
final class PendingBatchInfo {
    let batchEndTime: UInt32
    let batchNum: Int32
    /// The install id the batch was collected under; it uploads as `K-InstallId`.
    let installId: KGuid
    var size: Int

    init(_ batchEndTime: UInt32, _ batchNum: Int32, _ installId: KGuid, size: Int) {
        self.batchEndTime = batchEndTime
        self.batchNum = batchNum
        self.installId = installId
        self.size = size
    }

    /// A batch this instance just wrote.
    convenience init(_ batch: KBatch, size: Int) {
        self.init(batch.batchEndTime, batch.batchNum, batch.installId, size: size)
    }
}

/// A small mutable ordered list of pending batches. Not thread-safe: `KBatchQueue` guards it with its
/// `lock`.
final class PendingList {
    private(set) var items = [PendingBatchInfo]()
    var count: Int { items.count }
    var isEmpty: Bool { items.isEmpty }
    func add(_ info: PendingBatchInfo) { items.append(info) }
    func removeFirst() { items.removeFirst() }
    func removeAll() { items.removeAll() }
    func sort() {
        items.sort {
            $0.batchEndTime != $1.batchEndTime ? $0.batchEndTime < $1.batchEndTime : $0.batchNum < $1.batchNum
        }
    }
    subscript(_ i: Int) -> PendingBatchInfo {
        get { items[i] }
        set { items[i] = newValue }
    }
}
