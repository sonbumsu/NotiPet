import Foundation

// api/openapi.yaml 의 스키마와 1:1로 맞춘 모델.
// 명세가 바뀌면 Tests/LighthouseSDKTests/ContractTests.swift 가 api/examples 로 어긋남을 잡는다.

public enum Platform: String, Codable, Sendable, CaseIterable {
    case macOS
    case iOS
}

public enum Architecture: String, Codable, Sendable, CaseIterable {
    case arm64
    case x86_64
}

/// 보고를 보낸 앱과 기기 환경. 사람을 식별할 수 있는 정보는 넣지 않는다.
public struct AppInfo: Codable, Sendable, Equatable {
    public var bundleID: String
    public var version: String
    public var build: String
    public var platform: Platform
    public var osVersion: String
    public var architecture: Architecture

    public init(bundleID: String, version: String, build: String, platform: Platform,
                osVersion: String, architecture: Architecture) {
        self.bundleID = bundleID
        self.version = version
        self.build = build
        self.platform = platform
        self.osVersion = osVersion
        self.architecture = architecture
    }
}

public enum EventType: String, Codable, Sendable {
    case launch
}

public struct Event: Codable, Sendable, Equatable, Identifiable {
    /// SDK가 만든 ID. 다시 보내도 서버가 한 번만 센다.
    public var id: UUID
    public var type: EventType
    public var occurredAt: Date

    public init(id: UUID = UUID(), type: EventType, occurredAt: Date = Date()) {
        self.id = id
        self.type = type
        self.occurredAt = occurredAt
    }
}

/// `POST /v1/events` 본문
public struct EventBatch: Codable, Sendable, Equatable {
    /// 서버가 한 번에 받는 최대 이벤트 수 (명세의 maxItems)
    public static let maxEvents = 100

    public var installID: UUID
    public var app: AppInfo
    public var events: [Event]

    public init(installID: UUID, app: AppInfo, events: [Event]) {
        self.installID = installID
        self.app = app
        self.events = events
    }
}

public enum CrashKind: String, Codable, Sendable {
    case crash
    case hang
}

/// `POST /v1/crashes` 본문
public struct CrashReport: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var installID: UUID
    public var app: AppInfo
    public var occurredAt: Date
    public var kind: CrashKind
    public var exceptionType: Int?
    public var exceptionCode: Int?
    public var signal: Int?
    public var terminationReason: String?
    /// MetricKit 진단 원본 (`MXDiagnostic.jsonRepresentation()`)
    public var diagnostic: JSONValue

    public init(id: UUID = UUID(), installID: UUID, app: AppInfo, occurredAt: Date, kind: CrashKind,
                exceptionType: Int? = nil, exceptionCode: Int? = nil, signal: Int? = nil,
                terminationReason: String? = nil, diagnostic: JSONValue) {
        self.id = id
        self.installID = installID
        self.app = app
        self.occurredAt = occurredAt
        self.kind = kind
        self.exceptionType = exceptionType
        self.exceptionCode = exceptionCode
        self.signal = signal
        self.terminationReason = terminationReason
        self.diagnostic = diagnostic
    }
}

/// `GET /v1/apps/{bundleID}/releases/latest` 응답
public struct ReleaseInfo: Codable, Sendable, Equatable {
    public var version: String
    public var build: String
    public var publishedAt: Date
    public var minimumOSVersion: String
    public var architectures: [Architecture]
    public var downloadURL: URL
    public var sha256: String
    public var notes: String?

    public init(version: String, build: String, publishedAt: Date, minimumOSVersion: String,
                architectures: [Architecture], downloadURL: URL, sha256: String, notes: String? = nil) {
        self.version = version
        self.build = build
        self.publishedAt = publishedAt
        self.minimumOSVersion = minimumOSVersion
        self.architectures = architectures
        self.downloadURL = downloadURL
        self.sha256 = sha256
        self.notes = notes
    }
}
