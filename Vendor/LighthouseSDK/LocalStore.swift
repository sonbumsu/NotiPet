import Foundation

/// 아직 보내지 못한 실행 기록 하나. 보낼 때 같은 앱 정보끼리 묶는다
/// (기록한 뒤 앱이 업데이트돼도 기록할 때의 버전으로 보내도록 앱 정보를 같이 저장한다).
struct QueuedEvent: Codable, Sendable, Equatable {
    var app: AppInfo
    var event: Event
}

/// SDK가 디스크에 두는 것: 익명 설치 ID, 보내지 못한 실행 기록·크래시 보고, 수집 끄기 설정.
///
/// 상태 없이 폴더 주소만 갖는다. 대기열을 고치는 일은 `Collector` actor 안에서만 한다.
/// 폴더 구조:
/// ```
/// <directory>/install-id          익명 설치 ID (앱마다 따로)
/// <directory>/events.json         [QueuedEvent]
/// <directory>/crashes/<id>.json   CrashReport 하나씩
/// <directory>/collection-disabled 있으면 사용자가 수집을 끈 것
/// <directory>/crash-log-cursor    마지막으로 훑은 macOS 크래시 리포트의 수정 시각 (ISO 8601)
/// ```
struct LocalStore: Sendable {
    /// 쌓아 둘 최대 개수. 오래 오프라인이어도 디스크를 계속 쓰지 않게 오래된 것부터 버린다.
    static let maxQueuedEvents = 1000
    static let maxQueuedCrashes = 50

    let directory: URL

    /// `~/Library/Application Support/<bundleID>/Lighthouse` (샌드박스 앱은 컨테이너 안).
    /// 샌드박스 밖 앱끼리는 Application Support를 같이 쓰므로 번들 ID 폴더 안에 둔다.
    static func `default`(bundleID: String) -> LocalStore {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return LocalStore(directory: base
            .appendingPathComponent(bundleID, isDirectory: true)
            .appendingPathComponent("Lighthouse", isDirectory: true))
    }

    private var installIDURL: URL { directory.appendingPathComponent("install-id") }
    private var eventsURL: URL { directory.appendingPathComponent("events.json") }
    private var crashesDirectory: URL { directory.appendingPathComponent("crashes", isDirectory: true) }
    private var disabledMarkerURL: URL { directory.appendingPathComponent("collection-disabled") }
    private var crashLogCursorURL: URL { directory.appendingPathComponent("crash-log-cursor") }

    // MARK: 수집 끄기

    var isCollectionDisabledByUser: Bool {
        FileManager.default.fileExists(atPath: disabledMarkerURL.path)
    }

    /// 끄면 지금까지 모은 것과 설치 ID도 지운다. 다시 켜면 새 설치 ID로 시작한다.
    func setCollectionDisabledByUser(_ disabled: Bool) throws {
        if disabled {
            try write(Data(), to: disabledMarkerURL)
            try removeAllCollectedData()
        } else {
            try removeIfExists(disabledMarkerURL)
        }
    }

    func removeAllCollectedData() throws {
        try removeIfExists(installIDURL)
        try removeIfExists(eventsURL)
        try removeIfExists(crashesDirectory)
    }

    // MARK: macOS 크래시 리포트 cursor

    /// 수집을 꺼도 지우지 않는다: 꺼져 있던 동안의 크래시를 나중에 켰을 때 보내지 않게.
    func crashLogCursor() -> Date? {
        guard let data = try? Data(contentsOf: crashLogCursorURL) else { return nil }
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }

    func setCrashLogCursor(_ date: Date) throws {
        try write(Data(date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)).utf8),
                  to: crashLogCursorURL)
    }

    // MARK: 설치 ID

    /// 앱별 익명 설치 ID. 없으면 만들어 저장한다.
    func installID() throws -> UUID {
        if let data = try? Data(contentsOf: installIDURL),
           let id = UUID(uuidString: String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) {
            return id
        }
        let id = UUID()
        try write(Data(id.uuidString.utf8), to: installIDURL)
        return id
    }

    // MARK: 실행 기록 대기열

    /// 파일이 없거나 깨졌으면 빈 대기열로 본다 (깨진 파일 때문에 수집이 영영 멈추지 않게).
    func loadEvents() -> [QueuedEvent] {
        guard let data = try? Data(contentsOf: eventsURL) else { return [] }
        return (try? Lighthouse.makeDecoder().decode([QueuedEvent].self, from: data)) ?? []
    }

    func appendEvent(_ event: QueuedEvent) throws {
        var events = loadEvents()
        events.append(event)
        if events.count > Self.maxQueuedEvents {
            events.removeFirst(events.count - Self.maxQueuedEvents)
        }
        try saveEvents(events)
    }

    func removeEvents(ids: Set<UUID>) throws {
        let events = loadEvents()
        let remaining = events.filter { !ids.contains($0.event.id) }
        guard remaining.count != events.count else { return }
        try saveEvents(remaining)
    }

    private func saveEvents(_ events: [QueuedEvent]) throws {
        if events.isEmpty {
            try removeIfExists(eventsURL)
        } else {
            try write(try Lighthouse.makeEncoder().encode(events), to: eventsURL)
        }
    }

    // MARK: 크래시 대기열

    func saveCrash(_ report: CrashReport) throws {
        try write(try Lighthouse.makeEncoder().encode(report), to: crashFileURL(report.id))
        let reports = loadCrashes()
        if reports.count > Self.maxQueuedCrashes {
            for old in reports.prefix(reports.count - Self.maxQueuedCrashes) {
                try removeCrash(id: old.id)
            }
        }
    }

    /// 오래된 것부터. 읽을 수 없는 파일은 지운다.
    func loadCrashes() -> [CrashReport] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: crashesDirectory, includingPropertiesForKeys: nil)) ?? []
        var reports: [CrashReport] = []
        for file in files where file.pathExtension == "json" {
            if let data = try? Data(contentsOf: file),
               let report = try? Lighthouse.makeDecoder().decode(CrashReport.self, from: data) {
                reports.append(report)
            } else {
                try? FileManager.default.removeItem(at: file)
            }
        }
        return reports.sorted { $0.occurredAt < $1.occurredAt }
    }

    func removeCrash(id: UUID) throws {
        try removeIfExists(crashFileURL(id))
    }

    private func crashFileURL(_ id: UUID) -> URL {
        crashesDirectory.appendingPathComponent("\(id.uuidString).json")
    }

    // MARK: 파일

    private func write(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    private func removeIfExists(_ url: URL) throws {
        do {
            try FileManager.default.removeItem(at: url)
        } catch CocoaError.fileNoSuchFile {
            // 이미 없음
        }
    }
}
