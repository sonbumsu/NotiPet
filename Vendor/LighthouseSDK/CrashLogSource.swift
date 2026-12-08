#if os(macOS)
import Foundation

/// macOS가 남기는 크래시 리포트(`~/Library/Logs/DiagnosticReports/<실행 파일>-<시각>.ips`)를 읽어
/// MetricKit 진단과 같은 모양의 JSON으로 바꾼다 (docs/ARCHITECTURE.md D3).
///
/// MetricKit은 macOS에서 크래시 진단을 넘겨 주는 때가 일정하지 않아서(며칠씩 오지 않기도 한다),
/// 크래시는 OS가 항상 남기는 이 리포트에서 받는다. 서버는 MetricKit 모양만 알면 되도록 바꿔서 넘긴다:
/// 크래시 난 스레드의 프레임마다 `binaryUUID` · `binaryName` · `offsetIntoBinaryTextSegment`
/// (= .ips의 `imageOffset`, 둘 다 실행 파일 `__TEXT` 시작에서의 거리).
struct CrashLogSource: Sendable {
    /// 크래시 리포트 하나 (MetricKit 모양으로 바꾼 진단)
    struct Entry: Sendable, Equatable {
        var id: UUID
        var json: Data
        var occurredAt: Date
        var modifiedAt: Date
    }

    /// 처음 실행할 때 이만큼 지난 리포트까지만 본다 (SDK를 넣기 전의 오래된 크래시는 보내지 않게)
    static let firstScanWindow: TimeInterval = 7 * 24 * 3600
    /// 한 번에 보낼 최대 개수 (크래시가 반복되는 앱이 대기열을 넘치게 하지 않게)
    static let maxPerScan = 10

    let directory: URL
    let executableName: String
    let bundleID: String

    /// 실제 사용자 홈의 리포트 폴더. 샌드박스 앱은 읽을 수 없다 (`isAvailable` false → MetricKit만 쓴다).
    static func `default`(executableName: String, bundleID: String) -> CrashLogSource {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return CrashLogSource(
            directory: home.appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true),
            executableName: executableName, bundleID: bundleID)
    }

    var isAvailable: Bool {
        (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) != nil
    }

    struct Scan: Sendable, Equatable {
        /// 이 앱의 크래시 리포트 (오래된 것부터)
        var entries: [Entry]
        /// 훑은 파일 중 가장 새 수정 시각 (다음 번 cursor). 읽지 못한 파일도 다시 보지 않게 넘긴다.
        var newestModifiedAt: Date?
    }

    /// `cursor`(마지막으로 훑은 리포트의 수정 시각)보다 새 리포트를 오래된 것부터.
    func scan(after cursor: Date?, now: Date = Date()) -> Scan {
        let since = cursor ?? now.addingTimeInterval(-Self.firstScanWindow)
        let prefix = executableName + "-"
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let candidates = files.compactMap { url -> (URL, Date)? in
            let name = url.lastPathComponent
            guard name.hasPrefix(prefix), name.hasSuffix(".ips"),
                  let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  modified > since else { return nil }
            return (url, modified)
        }
        .sorted { $0.1 < $1.1 }
        .suffix(Self.maxPerScan)

        let entries = candidates.compactMap { url, modified -> Entry? in
            guard let text = try? String(contentsOf: url, encoding: .utf8),
                  var entry = Self.parse(ips: text, bundleID: bundleID) else { return nil }
            entry.modifiedAt = modified
            return entry
        }
        return Scan(entries: entries, newestModifiedAt: candidates.last?.1)
    }

    // MARK: - .ips → MetricKit 모양

    /// .ips는 첫 줄이 머리(JSON), 나머지가 본문(JSON). 이 앱의 크래시(bug_type 309)만 읽는다.
    static func parse(ips text: String, bundleID: String) -> Entry? {
        guard let newline = text.firstIndex(of: "\n"),
              let header = try? JSONSerialization.jsonObject(with: Data(text[..<newline].utf8)) as? [String: Any],
              header["bug_type"] as? String == "309",
              header["bundleID"] as? String == bundleID,
              let body = try? JSONSerialization.jsonObject(with: Data(text[text.index(after: newline)...].utf8)) as? [String: Any],
              let threads = body["threads"] as? [[String: Any]],
              let images = body["usedImages"] as? [[String: Any]]
        else { return nil }

        let faulting = (body["faultingThread"] as? Int).flatMap { threads.indices.contains($0) ? threads[$0] : nil }
            ?? threads.first { $0["triggered"] as? Bool == true }
        guard let frames = faulting?["frames"] as? [[String: Any]], !frames.isEmpty else { return nil }

        // 프레임: 맨 위(크래시 지점)가 바깥, 아래 프레임이 subFrames로 들어간다 (MetricKit과 같은 중첩)
        var nested: [String: Any]?
        for frame in frames.prefix(128).reversed() {
            guard let index = frame["imageIndex"] as? Int, images.indices.contains(index),
                  let offset = (frame["imageOffset"] as? NSNumber)?.intValue else { continue }
            let image = images[index]
            var node: [String: Any] = [
                "binaryName": image["name"] as? String ?? "?",
                "offsetIntoBinaryTextSegment": offset,
                "sampleCount": 1,
            ]
            if let uuid = image["uuid"] as? String { node["binaryUUID"] = uuid.uppercased() }
            if let base = (image["base"] as? NSNumber)?.intValue { node["address"] = base + offset }
            if let child = nested { node["subFrames"] = [child] }
            nested = node
        }
        guard let root = nested else { return nil }

        let exception = body["exception"] as? [String: Any]
        var meta: [String: Any] = ["bundleIdentifier": bundleID, "source": "crashReport"]
        meta["appVersion"] = header["app_version"] as? String
        meta["appBuildVersion"] = header["build_version"] as? String
        meta["osVersion"] = header["os_version"] as? String
        meta["platformArchitecture"] = (body["cpuType"] as? String).map(architecture(fromCPUType:))
        meta["exceptionType"] = (exception?["type"] as? String).flatMap { machExceptions[$0] }
        meta["exceptionCode"] = (exception?["rawCodes"] as? [NSNumber])?.first?.intValue
        meta["signal"] = (exception?["signal"] as? String).flatMap { signals[$0] }
        meta["terminationReason"] = (body["termination"] as? [String: Any])?["indicator"] as? String

        let diagnostic: [String: Any] = [
            "callStackTree": [
                "callStackPerThread": true,
                "callStacks": [["threadAttributed": true, "callStackRootFrames": [root]]],
            ],
            "diagnosticMetaData": meta,
        ]
        guard let json = try? JSONSerialization.data(withJSONObject: diagnostic, options: [.sortedKeys]) else {
            return nil
        }
        let occurredAt = (header["timestamp"] as? String).flatMap(parseTimestamp) ?? Date()
        // incident_id는 리포트마다 고유하다 → 같은 파일을 다시 읽어도 서버는 한 번만 센다
        let id = (header["incident_id"] as? String).flatMap(UUID.init(uuidString:))
            ?? (try? CrashReport.stableID(for: JSONValue(data: json), kind: .crash))
            ?? UUID()
        return Entry(id: id, json: json, occurredAt: occurredAt, modifiedAt: occurredAt)
    }

    /// "2026-12-08 23:39:19.00 +0900"
    static func parseTimestamp(_ text: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        for format in ["yyyy-MM-dd HH:mm:ss.SS Z", "yyyy-MM-dd HH:mm:ss Z"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: text) { return date }
        }
        return nil
    }

    /// "ARM-64" → "arm64", "X86-64" → "x86_64"
    static func architecture(fromCPUType cpu: String) -> String {
        cpu.uppercased().hasPrefix("ARM") ? "arm64" : "x86_64"
    }

    /// <mach/exception_types.h>
    static let machExceptions: [String: Int] = [
        "EXC_BAD_ACCESS": 1, "EXC_BAD_INSTRUCTION": 2, "EXC_ARITHMETIC": 3, "EXC_EMULATION": 4,
        "EXC_SOFTWARE": 5, "EXC_BREAKPOINT": 6, "EXC_SYSCALL": 7, "EXC_MACH_SYSCALL": 8,
        "EXC_RPC_ALERT": 9, "EXC_CRASH": 10, "EXC_RESOURCE": 11, "EXC_GUARD": 12, "EXC_CORPSE_NOTIFY": 13,
    ]

    /// <sys/signal.h> (macOS)
    static let signals: [String: Int] = [
        "SIGHUP": 1, "SIGINT": 2, "SIGQUIT": 3, "SIGILL": 4, "SIGTRAP": 5, "SIGABRT": 6, "SIGEMT": 7,
        "SIGFPE": 8, "SIGKILL": 9, "SIGBUS": 10, "SIGSEGV": 11, "SIGSYS": 12, "SIGPIPE": 13,
    ]
}
#endif
