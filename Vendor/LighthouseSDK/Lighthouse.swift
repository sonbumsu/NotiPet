import Foundation
import os

/// SDK 진입점. 앱이 켜질 때 한 번 `Lighthouse.start(_:)`를 부른다.
///
/// ```swift
/// try Lighthouse.start(.init(endpoint: URL(string: "https://lighthouse.example.com")!,
///                            ingestKey: "lh_..."))
/// // 새 버전 확인 (macOS)
/// if let release = try await Lighthouse.checkForUpdate() { ... }
/// // 설정 화면의 "사용 통계 보내기" 스위치
/// Lighthouse.isCollectionEnabled = false
/// ```
public enum Lighthouse {
    public static let sdkVersion = "0.2.0"

    public struct Configuration: Sendable, Equatable {
        /// 서버 주소 (예: https://lighthouse.example.com)
        public var endpoint: URL
        /// 앱별 수집용 키 (`X-Lighthouse-Key`). 앱 안에 들어가므로 비밀이 아니다.
        public var ingestKey: String
        /// 앱이 정하는 수집 스위치 (예: 디버그 빌드에서 끄기). false면 아무것도 보내지 않는다.
        /// 사용자가 끄는 스위치는 `Lighthouse.isCollectionEnabled`.
        public var isCollectionEnabled: Bool

        public init(endpoint: URL, ingestKey: String, isCollectionEnabled: Bool = true) {
            self.endpoint = endpoint
            self.ingestKey = ingestKey
            self.isCollectionEnabled = isCollectionEnabled
        }

        /// 잘못된 설정을 앱 개발 중에 바로 알 수 있게 검사한다.
        public func validate() throws(ConfigurationError) {
            guard !ingestKey.trimmingCharacters(in: .whitespaces).isEmpty else { throw .emptyIngestKey }
            guard let scheme = endpoint.scheme?.lowercased(), let host = endpoint.host?.lowercased() else {
                throw .invalidEndpoint
            }
            // 키와 기기 정보가 오가므로 https만 허용한다. 로컬 개발 서버만 예외.
            let isLocal = host == "localhost" || host == "127.0.0.1"
            guard scheme == "https" || (scheme == "http" && isLocal) else { throw .insecureEndpoint }
        }
    }

    public enum ConfigurationError: Error, Equatable {
        case emptyIngestKey
        case invalidEndpoint
        case insecureEndpoint
    }

    // MARK: - 시작

    /// 실행 기록을 남기고, 쌓인 기록·크래시를 보내고, MetricKit 진단을 받기 시작한다.
    /// 무거운 일은 모두 백그라운드에서 하므로 앱 실행을 늦추지 않는다. 두 번째 호출은 무시한다.
    public static func start(_ configuration: Configuration) throws(ConfigurationError) {
        try configuration.validate()
        let app = AppInfo.current()
        let runtime = Runtime(
            configuration: configuration, app: app,
            store: .default(bundleID: app.bundleID), transport: URLSessionTransport())

        let isFirst = state.withLock { current -> Bool in
            guard current == nil else { return false }
            current = runtime
            return true
        }
        guard isFirst else {
            log.notice("Lighthouse.start는 한 번만 부르면 돼요. 두 번째 호출은 무시했어요.")
            return
        }

        let collector = runtime.collector
        Task.detached(priority: .utility) {
            #if os(macOS)
            // macOS: 크래시는 OS의 크래시 리포트에서, 멈춤은 MetricKit에서 (D3).
            // 샌드박스 앱처럼 리포트 폴더를 읽을 수 없으면 크래시도 MetricKit에서 받는다.
            let crashLogs = CrashLogSource.default(
                executableName: ProcessInfo.processInfo.processName, bundleID: app.bundleID)
            let readsCrashLogs = crashLogs.isAvailable
            subscribeToMetricKit(collector: collector, app: app, includeCrashes: !readsCrashLogs)
            await collector.recordLaunch()
            if readsCrashLogs { await collector.collectCrashLogs(from: crashLogs) }
            await collector.flush()
            if readsCrashLogs {
                // 바로 다시 켠 경우 OS가 이전 크래시의 리포트를 아직 쓰는 중일 수 있어 한 번 더 본다
                try? await Task.sleep(for: .seconds(60))
                await collector.collectCrashLogs(from: crashLogs)
                await collector.flush()
            }
            #else
            #if canImport(MetricKit)
            // MetricKit 등록도 메인 스레드 밖에서 (실행 시간 측정: README의 "앱 실행 시간에 주는 영향")
            subscribeToMetricKit(collector: collector, app: app, includeCrashes: true)
            #endif
            await collector.recordLaunch()
            await collector.flush()
            #endif
        }
    }

    #if canImport(MetricKit)
    private static func subscribeToMetricKit(collector: Collector, app: AppInfo, includeCrashes: Bool) {
        let source = MetricKitSource { received in
            // 크래시를 리포트 파일에서 받는 중이면 MetricKit 크래시는 버린다 (같은 크래시를 두 번 세지 않게)
            let diagnostics = includeCrashes ? received : received.filter { $0.kind == .hang }
            guard !diagnostics.isEmpty else { return }
            Task.detached(priority: .utility) {
                await collector.enqueue { installID in
                    diagnostics.compactMap {
                        try? CrashReport.fromDiagnostic(
                            $0.json, kind: $0.kind, occurredAt: $0.occurredAt,
                            installID: installID, currentApp: app)
                    }
                }
                await collector.flush()
            }
        }
        metricKitSource.withLock { $0 = source }
        source.start()
    }
    #endif

    // MARK: - 수집 끄기

    /// 사용자가 끄고 켜는 수집 동의 (기본 켜짐, 앱을 다시 켜도 유지).
    /// 끄면 보내지 못한 기록과 익명 설치 ID도 지운다. 다시 켜면 새 설치 ID로 시작한다.
    /// `start(_:)` 전에도 읽고 쓸 수 있다.
    public static var isCollectionEnabled: Bool {
        get { !currentStore.isCollectionDisabledByUser }
        set {
            // 디스크에는 바로 반영한다 (스위치를 끈 직후 앱이 꺼져도 남은 기록이 나가지 않게).
            do {
                try currentStore.setCollectionDisabledByUser(!newValue)
            } catch {
                log.error("수집 설정을 저장하지 못했어요: \(error.localizedDescription, privacy: .public)")
            }
            if !newValue, let collector = state.withLock({ $0?.collector }) {
                Task { await collector.cancelRetries() }
            }
        }
    }

    // MARK: - 보내기

    /// 쌓인 기록을 지금 보낸다. 보통은 부를 필요 없다 (시작할 때와 크래시 진단을 받았을 때 보낸다).
    public static func flush() async {
        await state.withLock { $0?.collector }?.flush()
    }

    // MARK: - 새 버전 확인

    /// 지금 버전보다 새 버전이 있으면 그 정보를, 이미 최신이면 nil을 준다 (macOS 앱용. iOS는 항상 nil).
    /// 이 Mac의 OS 버전에서 설치할 수 없는 버전(`minimumOSVersion`이 더 높음)도 nil.
    /// 수집 동의와 상관없이 동작한다 (앱 버전·칩 종류만 보내고 서버는 저장하지 않는다).
    public static func checkForUpdate() async throws -> ReleaseInfo? {
        guard let runtime = state.withLock({ $0 }) else { throw UpdateCheckError.notStarted }
        guard runtime.app.platform == .macOS else { return nil }
        guard let release = try await runtime.client.latestRelease(for: runtime.app) else { return nil }
        return release.supports(osVersion: runtime.app.osVersion) ? release : nil
    }

    // MARK: - JSON

    /// 서버와 주고받는 JSON 규칙 (docs/ARCHITECTURE.md D7): camelCase 키, ISO 8601 시각.
    public static func makeEncoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys]
        return e
    }

    public static func makeDecoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    // MARK: - 내부 상태

    struct Runtime: Sendable {
        let app: AppInfo
        let store: LocalStore
        let client: APIClient
        let collector: Collector

        init(configuration: Configuration, app: AppInfo, store: LocalStore, transport: any HTTPTransport,
             schedulesRetries: Bool = true) {
            self.app = app
            self.store = store
            self.client = APIClient(
                endpoint: configuration.endpoint, ingestKey: configuration.ingestKey, transport: transport)
            self.collector = Collector(
                client: client, store: store, app: app,
                isEnabledByApp: configuration.isCollectionEnabled, schedulesRetries: schedulesRetries)
        }
    }

    private static let state = OSAllocatedUnfairLock<Runtime?>(initialState: nil)
    #if canImport(MetricKit)
    /// MXMetricManager는 구독자를 약하게 잡으므로 여기서 붙잡아 둔다.
    private static let metricKitSource = OSAllocatedUnfairLock<MetricKitSource?>(initialState: nil)
    #endif
    private static let log = Logger(subsystem: "Lighthouse", category: "Lighthouse")

    private static var currentStore: LocalStore {
        state.withLock { $0?.store } ?? .default(bundleID: AppInfo.current().bundleID)
    }
}

extension ReleaseInfo {
    /// 이 OS 버전에 설치할 수 있는지 ("26.1" ≥ "26.0.1"처럼 자리마다 숫자로 비교).
    /// 버전 문자열을 읽을 수 없으면 막지 않는다.
    public func supports(osVersion: String) -> Bool {
        guard let minimum = Self.numbers(minimumOSVersion), let current = Self.numbers(osVersion) else {
            return true
        }
        for i in 0..<max(minimum.count, current.count) {
            let m = i < minimum.count ? minimum[i] : 0
            let c = i < current.count ? current[i] : 0
            if m != c { return c > m }
        }
        return true
    }

    private static func numbers(_ version: String) -> [Int]? {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard !parts.isEmpty, parts.allSatisfy({ $0 != nil }) else { return nil }
        return parts.compactMap { $0 }
    }
}
