import Foundation
import MetricKit

/// Saves the diagnostic payloads MetricKit delivers about Platform (crashes, hangs, CPU and disk-write exceptions,
/// with call stacks) into `Diagnostics`, including any delivered while it wasn't listening.
public final class SystemReports: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {
    private let diagnostics: Diagnostics

    public init(diagnostics: Diagnostics) {
        self.diagnostics = diagnostics
    }

    public func start() {
        let manager = MXMetricManager.shared
        manager.add(self)
        save(manager.pastDiagnosticPayloads)
    }

    public func didReceive(_ payloads: [MXDiagnosticPayload]) {
        save(payloads)
    }

    private func save(_ payloads: [MXDiagnosticPayload]) {
        for payload in payloads {
            let report = diagnostics.saveSystemReport(
                payload.jsonRepresentation(), periodEnd: payload.timeStampEnd,
                crashes: payload.crashDiagnostics?.count ?? 0, hangs: payload.hangDiagnostics?.count ?? 0,
                cpuExceptions: payload.cpuExceptionDiagnostics?.count ?? 0,
                diskWriteExceptions: payload.diskWriteExceptionDiagnostics?.count ?? 0)
            if let report {
                Log.app.notice("MetricKit report: \(report.crashes) crash(es), \(report.hangs) hang(s), \(report.cpuExceptions) CPU and \(report.diskWriteExceptions) disk-write exception(s)")
            }
        }
    }
}
