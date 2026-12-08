#if canImport(MetricKit)
import Foundation
import MetricKit
import os

/// MetricKit이 넘겨 주는 크래시·멈춤 진단을 받는다 (docs/ARCHITECTURE.md D3).
/// OS가 모아 두었다가 보통 다음 실행 때(최대 하루 늦게) `didReceive(_:)`로 넘긴다.
final class MetricKitSource: NSObject, MXMetricManagerSubscriber, Sendable {
    /// 진단 원본 → 크래시 보고 (설치 ID는 받는 쪽이 채운다)
    typealias Diagnostic = (json: Data, kind: CrashKind, occurredAt: Date)

    private let onDiagnostics: @Sendable ([Diagnostic]) -> Void

    init(onDiagnostics: @escaping @Sendable ([Diagnostic]) -> Void) {
        self.onDiagnostics = onDiagnostics
    }

    func start() {
        MXMetricManager.shared.add(self)
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        // MetricKit 객체는 Sendable이 아니므로 여기서 바로 JSON으로 바꿔 넘긴다.
        var diagnostics: [Diagnostic] = []
        for payload in payloads {
            let occurredAt = payload.timeStampEnd
            for crash in payload.crashDiagnostics ?? [] {
                diagnostics.append((crash.jsonRepresentation(), .crash, occurredAt))
            }
            for hang in payload.hangDiagnostics ?? [] {
                diagnostics.append((hang.jsonRepresentation(), .hang, occurredAt))
            }
        }
        Logger(subsystem: "Lighthouse", category: "MetricKit")
            .info("진단 \(diagnostics.count, privacy: .public)개를 받았어요.")
        if !diagnostics.isEmpty { onDiagnostics(diagnostics) }
    }
}
#endif
