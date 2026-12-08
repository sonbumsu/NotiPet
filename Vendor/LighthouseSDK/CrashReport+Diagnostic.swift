import CryptoKit
import Foundation

extension CrashReport {
    /// MetricKit 진단 원본(`MXDiagnostic.jsonRepresentation()`)으로 크래시 보고를 만든다.
    ///
    /// - 앱 버전·OS 버전·칩은 진단의 `diagnosticMetaData`를 따른다. 크래시는 이전 버전에서 났을 수 있어서
    ///   (MetricKit은 최대 하루 늦게 준다) 지금 앱 정보보다 진단 쪽이 맞다. 없는 값만 지금 앱 정보로 채운다.
    /// - id는 진단 내용으로 정한다. MetricKit이 같은 진단을 다시 넘겨도 서버가 한 번만 센다.
    static func fromDiagnostic(
        _ json: Data, kind: CrashKind, occurredAt: Date, installID: UUID, currentApp: AppInfo
    ) throws -> CrashReport {
        let diagnostic = try JSONValue(data: json)
        let meta = diagnostic["diagnosticMetaData"]

        var app = currentApp
        if let version = meta?["appVersion"]?.stringValue { app.version = version }
        if let build = meta?["appBuildVersion"]?.stringValue { app.build = build }
        if let os = meta?["osVersion"]?.stringValue.flatMap(Self.versionNumber(in:)) { app.osVersion = os }
        if let arch = meta?["platformArchitecture"]?.stringValue.flatMap(Self.architecture(from:)) {
            app.architecture = arch
        }

        return CrashReport(
            id: try Self.stableID(for: diagnostic, kind: kind),
            installID: installID,
            app: app,
            occurredAt: occurredAt,
            kind: kind,
            exceptionType: meta?["exceptionType"]?.intValue,
            exceptionCode: meta?["exceptionCode"]?.intValue,
            signal: meta?["signal"]?.intValue,
            terminationReason: meta?["terminationReason"]?.stringValue,
            diagnostic: diagnostic
        )
    }

    /// 진단 내용(키 정렬한 JSON)의 SHA-256 앞 16바이트로 만든 UUID (RFC 9562 버전 8).
    static func stableID(for diagnostic: JSONValue, kind: CrashKind) throws -> UUID {
        var data = Data(kind.rawValue.utf8)
        data.append(try Lighthouse.makeEncoder().encode(diagnostic))
        var bytes = Array(SHA256.hash(data: data).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x80 // 버전 8
        bytes[8] = (bytes[8] & 0x3F) | 0x80 // RFC 변형
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    /// "macOS 26.6.2 (25G72)" → "26.6.2"
    static func versionNumber(in text: String) -> String? {
        text.split(separator: " ")
            .first { part in part.contains(".") && part.allSatisfy { $0.isNumber || $0 == "." } }
            .map(String.init)
    }

    /// "arm64e" → arm64, "x86_64" → x86_64
    static func architecture(from text: String) -> Architecture? {
        if text.hasPrefix("arm64") { return .arm64 }
        if text.hasPrefix("x86_64") { return .x86_64 }
        return nil
    }
}

extension JSONValue {
    var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    var intValue: Int? {
        switch self {
        case .int(let v): return Int(exactly: v)
        case .double(let v): return Int(exactly: v)
        case .string(let s): return Int(s)
        default: return nil
        }
    }
}
