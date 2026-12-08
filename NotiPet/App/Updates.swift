// Updates.swift
// 등대(Lighthouse) 연동: 새 버전 확인 알림창과 SDK 설정.

import AppKit

/// 등대(Lighthouse) 연동: 새 버전 알림 · 크래시 수집 · 익명 사용 통계.
/// SDK 소스는 Vendor/LighthouseSDK (scripts/update-lighthouse.sh 로 복사). 무엇을 보내는지는 README의 "익명 사용 통계".
enum Updates {
    /// 수집용 키는 앱 안에 들어가는 값이라 비밀이 아니다 (앱 구분과 요청 수 제한용).
    static let configuration = Lighthouse.Configuration(
        endpoint: URL(string: "https://deungdae-server-latest.onrender.com")!,
        ingestKey: "lh_d36d172f6febeb6b0e74c747cbde58f5eb4af764b2aa728e"
    )

    static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
    }

    static func start() {
        do {
            try Lighthouse.start(configuration)
        } catch {
            NSLog("Lighthouse 설정 오류: \(error)")
        }
    }

    /// 새 버전 정보 창. 사용자가 "내려받기"를 누르면 내려받기 주소를 연다.
    static func presentNewVersion(_ release: ReleaseInfo) {
        let alert = NSAlert()
        alert.messageText = "노티펫 \(release.version)이 나왔어요"
        var text = "지금 버전: \(currentVersion)"
        if let notes = release.notes, !notes.isEmpty { text += "\n\n\(notes)" }
        alert.informativeText = text
        alert.addButton(withTitle: "내려받기")
        alert.addButton(withTitle: "나중에")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            NSWorkspace.shared.open(release.downloadURL)
        }
    }

    static func presentUpToDate() {
        let alert = NSAlert()
        alert.messageText = "최신 버전이에요"
        alert.informativeText = "노티펫 \(currentVersion)"
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    static func presentCheckFailed(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = "새 버전을 확인하지 못했어요"
        alert.informativeText = "잠시 뒤에 다시 시도해 주세요. 서버가 쉬고 있었다면 깨어나는 데 30초쯤 걸려요.\n(\(error.localizedDescription))"
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}
