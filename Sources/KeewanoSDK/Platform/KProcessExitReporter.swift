#if canImport(MetricKit)

import Foundation
import MetricKit

/// Reports **abnormal terminations of previous app processes** — crashes, watchdog hangs, and
/// CPU/disk resource exceptions — that the in-process exception handler cannot observe, because the
/// process was already gone (or died in a way `NSSetUncaughtExceptionHandler` never sees: a Swift
/// runtime trap, a fatal signal, or an OOM kill).
///
/// The source is MetricKit: the OS delivers an `MXDiagnosticPayload` on a **later launch**
/// describing what went wrong. Diagnostic payloads arrived in iOS 14, well below this SDK's iOS 15
/// floor, so no availability check is needed.
///
/// Two things to know when verifying this:
///  - Payloads are delivered by the OS on its own schedule (typically the next launch, and at most
///    once per day), never synchronously after the crash.
///  - **The simulator does not generate MetricKit payloads.** This path can only be exercised on a
///    real device, so simulator runs will show nothing here — that is expected, not a failure.
///
/// A per-install watermark (``KStorage/loadLastExitTimestamp()``) makes each exit report exactly
/// once even if the OS re-delivers a payload.
final class KProcessExitReporter: NSObject {

    private let storage: KStorage
    private let report: (String) -> Void

    init(storage: KStorage, report: @escaping (String) -> Void) {
        self.storage = storage
        self.report = report
        super.init()
    }

    func start() {
        MXMetricManager.shared.add(self)
    }

    deinit {
        MXMetricManager.shared.remove(self)
    }

    /// Renders one diagnostic as the `ERROR_MSG` text we report, or nil for anything we don't treat as
    /// an abnormal exit. Kept free of MetricKit *delivery* state so the formatting is testable.
    static func message(for diagnostic: MXDiagnostic, timestampMillis: Int64) -> String? {
        let detail: String
        let kind: String

        switch diagnostic {
        case let crash as MXCrashDiagnostic:
            kind = "CRASH"
            var parts = [String]()
            if let type = crash.exceptionType { parts.append("exceptionType=\(type)") }
            if let code = crash.exceptionCode { parts.append("exceptionCode=\(code)") }
            if let signal = crash.signal { parts.append("signal=\(signal)") }
            if let reason = crash.terminationReason, !reason.isEmpty { parts.append(reason) }
            detail = parts.joined(separator: " ")
        case let hang as MXHangDiagnostic:
            kind = "HANG"
            detail = "duration=\(hang.hangDuration)"
        case let cpu as MXCPUExceptionDiagnostic:
            kind = "CPU_EXCEPTION"
            detail = "totalCPUTime=\(cpu.totalCPUTime) totalSampledTime=\(cpu.totalSampledTime)"
        case let disk as MXDiskWriteExceptionDiagnostic:
            kind = "DISK_WRITE_EXCEPTION"
            detail = "writesCaused=\(disk.totalWritesCaused)"
        default:
            return nil
        }

        let suffix = detail.isEmpty ? "" : " — \(detail)"
        return "Prior session ended abnormally: \(kind)\(suffix) (t=\(timestampMillis / 1000))"
    }
}

extension KProcessExitReporter: MXMetricManagerSubscriber {

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        let lastReported = storage.loadLastExitTimestamp()
        var newest = lastReported

        // Oldest first, so the reported order matches the order things actually happened.
        for payload in payloads.sorted(by: { $0.timeStampEnd < $1.timeStampEnd }) {
            let millis = Int64(payload.timeStampEnd.timeIntervalSince1970 * 1000)
            if millis > newest { newest = millis }
            if millis <= lastReported { continue }

            // Built step by step: as one chained `??`/`+` expression, Swift 6.2 gives up
            // type-checking it and the file fails to compile.
            var diagnostics: [MXDiagnostic] = []
            if let crashes = payload.crashDiagnostics { diagnostics += crashes as [MXDiagnostic] }
            if let hangs = payload.hangDiagnostics { diagnostics += hangs as [MXDiagnostic] }
            if let cpu = payload.cpuExceptionDiagnostics { diagnostics += cpu as [MXDiagnostic] }
            if let disk = payload.diskWriteExceptionDiagnostics { diagnostics += disk as [MXDiagnostic] }

            for diagnostic in diagnostics {
                if let msg = Self.message(for: diagnostic, timestampMillis: millis) {
                    report(msg)
                }
            }
        }

        if newest > lastReported { storage.saveLastExitTimestamp(newest) }
    }

    /// Regular metric payloads carry aggregate counters rather than individual exits, so there is
    /// nothing here that maps onto a per-exit `ERROR_MSG`. Required by the protocol.
    func didReceive(_ payloads: [MXMetricPayload]) {}
}

#endif
