import Foundation

/// A cut point marks where a large in-memory batch can be split into a self-contained sub-batch.
final class CutPoint {
    let pos: Int
    let lastEventTime: Int64
    init(pos: Int, lastEventTime: Int64) {
        self.pos = pos
        self.lastEventTime = lastEventTime
    }
}

/// A batch of serialized events plus its metadata.
///
/// The event bytes live in `data`; batch metadata (ids, timestamps, custom-event version) is written
/// around them by `KSerializer`. `cutPositions` records where the collecting batch may be sliced.
final class KBatch {
    var installId: KGuid
    var userId: KGuid
    var dataSessionId: KGuid

    let data = KBuffer()
    var cutPositions = [CutPoint]()

    var batchNum: Int32 = 0
    var customEventsVersion: UInt32 = 0
    var batchStartTime: UInt32 = 0
    var batchEndTime: UInt32 = 0
    var batchVersion: UInt32 = KSerializer.CURRENT_BATCH_VERSION

    init(installId: KGuid, userId: KGuid, dataSessionId: KGuid) {
        self.installId = installId
        self.userId = userId
        self.dataSessionId = dataSessionId
    }
}
