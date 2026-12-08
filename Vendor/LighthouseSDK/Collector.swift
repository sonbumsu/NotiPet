import Foundation
import os

/// 실행 기록·크래시 보고를 디스크 대기열에 쌓고, 묶어서 서버로 보낸다.
///
/// - 먼저 디스크에 쓰고 나서 보낸다. 보내다 앱이 꺼지거나 오프라인이어도 다음에 이어서 보낸다.
/// - 서버가 받으면(202) 또는 거절하면(400) 대기열에서 지운다. id가 같으면 서버가 한 번만 세므로
///   보낸 직후 앱이 꺼져 다시 보내도 괜찮다.
/// - 429·5xx·네트워크 오류면 남겨 두고 30초부터 두 배씩(최대 1시간) 기다렸다 다시 보낸다.
actor Collector {
    static let initialRetryDelay: TimeInterval = 30
    static let maxRetryDelay: TimeInterval = 60 * 60

    private let client: APIClient
    private let store: LocalStore
    private let app: AppInfo
    /// 앱이 정한 스위치 (`Configuration.isCollectionEnabled`)
    private let isEnabledByApp: Bool
    /// 실패 뒤 스스로 다시 보낼지 (테스트에서는 끈다)
    private let schedulesRetries: Bool
    private let now: @Sendable () -> Date
    private let log = Logger(subsystem: "Lighthouse", category: "Collector")

    private var isFlushing = false
    /// 401을 받으면 이번 실행에서는 더 보내지 않는다.
    private var isStopped = false
    private var consecutiveFailures = 0
    private(set) var nextAttemptAt: Date?
    private var retryTask: Task<Void, Never>?

    init(client: APIClient, store: LocalStore, app: AppInfo, isEnabledByApp: Bool,
         schedulesRetries: Bool = true, now: @escaping @Sendable () -> Date = { Date() }) {
        self.client = client
        self.store = store
        self.app = app
        self.isEnabledByApp = isEnabledByApp
        self.schedulesRetries = schedulesRetries
        self.now = now
    }

    var isCollecting: Bool {
        isEnabledByApp && !store.isCollectionDisabledByUser
    }

    func installID() throws -> UUID {
        try store.installID()
    }

    // MARK: 기록

    func recordLaunch() {
        guard isCollecting else { return }
        do {
            try store.appendEvent(QueuedEvent(app: app, event: Event(type: .launch, occurredAt: now())))
        } catch {
            log.error("실행 기록을 저장하지 못했어요: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// MetricKit이 넘긴 진단. installID가 비어 있으면(아직 모름) 여기서 채운다.
    func enqueue(_ makeReports: @Sendable (UUID) -> [CrashReport]) {
        guard isCollecting else { return }
        do {
            for report in makeReports(try store.installID()) {
                try store.saveCrash(report)
            }
        } catch {
            log.error("크래시 보고를 저장하지 못했어요: \(error.localizedDescription, privacy: .public)")
        }
    }

    #if os(macOS)
    /// macOS 크래시 리포트에서 새 크래시를 대기열에 넣는다 (D3). 수집이 꺼져 있으면 넣지 않고 cursor만 넘긴다.
    func collectCrashLogs(from source: CrashLogSource) {
        let scan = source.scan(after: store.crashLogCursor(), now: now())
        guard let newest = scan.newestModifiedAt else { return }
        if isCollecting, !scan.entries.isEmpty {
            do {
                let installID = try store.installID()
                for entry in scan.entries {
                    var report = try CrashReport.fromDiagnostic(
                        entry.json, kind: .crash, occurredAt: entry.occurredAt, installID: installID, currentApp: app)
                    report.id = entry.id
                    try store.saveCrash(report)
                }
            } catch {
                // cursor를 넘기지 않는다 → 다음 실행 때 다시
                log.error("크래시 리포트를 저장하지 못했어요: \(error.localizedDescription, privacy: .public)")
                return
            }
        }
        do {
            try store.setCrashLogCursor(newest)
        } catch {
            log.error("크래시 리포트 위치를 저장하지 못했어요: \(error.localizedDescription, privacy: .public)")
        }
    }
    #endif

    // MARK: 보내기

    enum FlushOutcome: Equatable, Sendable {
        /// 대기열을 모두 비웠다 (보낼 것이 없었던 경우 포함)
        case done
        /// 보내지 않았다 (꺼짐·이미 보내는 중·401로 멈춤·다시 시도할 때가 아직 아님)
        case skipped
        /// 일부를 못 보내서 나중에 다시 보낸다
        case willRetry
        /// 401을 받아 이번 실행에서는 멈췄다
        case stopped
    }

    @discardableResult
    func flush() async -> FlushOutcome {
        guard isCollecting, !isStopped, !isFlushing else { return .skipped }
        if let nextAttemptAt, now() < nextAttemptAt { return .skipped }

        isFlushing = true
        defer { isFlushing = false }

        let installID: UUID
        do { installID = try store.installID() } catch { return .skipped }

        // 실행 기록: 앱 정보가 같은 것끼리, 100개씩
        for (app, events) in Self.group(store.loadEvents()) {
            for start in stride(from: 0, to: events.count, by: EventBatch.maxEvents) {
                let chunk = Array(events[start..<min(start + EventBatch.maxEvents, events.count)])
                let result = await client.postEvents(EventBatch(installID: installID, app: app, events: chunk))
                if let stop = handle(result) { return stop }
                // 보내는 동안 새로 쌓인 것을 잃지 않도록, 파일을 다시 읽어서 보낸 것만 지운다.
                try? store.removeEvents(ids: Set(chunk.map(\.id)))
            }
        }

        // 크래시 보고: 하나씩 (진단 원본이 커서)
        for report in store.loadCrashes() {
            let result = await client.postCrash(report)
            if let stop = handle(result) { return stop }
            try? store.removeCrash(id: report.id)
        }

        consecutiveFailures = 0
        nextAttemptAt = nil
        return .done
    }

    /// 보낸 결과에 따라 계속할지 정한다. nil이면 계속.
    private func handle(_ result: UploadResult) -> FlushOutcome? {
        switch result {
        case .accepted:
            return nil
        case .rejected:
            log.error("서버가 보고를 거절해서 버렸어요 (400). SDK와 서버의 API 명세 버전을 확인하세요.")
            return nil
        case .unauthorized:
            log.error("수집용 키가 틀렸어요 (401). 이번 실행에서는 보내지 않아요.")
            isStopped = true
            return .stopped
        case .retryLater(let after):
            scheduleRetry(after: after)
            return .willRetry
        }
    }

    private func scheduleRetry(after serverDelay: TimeInterval?) {
        consecutiveFailures += 1
        let backoff = min(Self.initialRetryDelay * pow(2, Double(consecutiveFailures - 1)), Self.maxRetryDelay)
        let delay = serverDelay ?? backoff
        nextAttemptAt = now().addingTimeInterval(delay)
        log.info("보내지 못해서 \(Int(delay), privacy: .public)초 뒤에 다시 보내요.")

        guard schedulesRetries else { return }
        retryTask?.cancel()
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            await self?.flush()
        }
    }

    // MARK: 수집 끄기

    /// 사용자가 수집을 끄면 (설정은 `Lighthouse.isCollectionEnabled`가 디스크에 쓴다) 예약한 재시도를 멈춘다.
    func cancelRetries() {
        retryTask?.cancel()
        retryTask = nil
        nextAttemptAt = nil
        consecutiveFailures = 0
    }

    // MARK: -

    /// 처음 나온 순서를 지키며 앱 정보별로 묶는다.
    static func group(_ queued: [QueuedEvent]) -> [(AppInfo, [Event])] {
        var groups: [(AppInfo, [Event])] = []
        for item in queued {
            if let index = groups.firstIndex(where: { $0.0 == item.app }) {
                groups[index].1.append(item.event)
            } else {
                groups.append((item.app, [item.event]))
            }
        }
        return groups
    }
}
