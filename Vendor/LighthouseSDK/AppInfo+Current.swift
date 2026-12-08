import Foundation

extension AppInfo {
    /// 지금 실행 중인 앱과 기기 환경. 번들 정보가 없으면(테스트 도구 등) 대신 쓸 값을 넣는다.
    public static func current(bundle: Bundle = .main, processInfo: ProcessInfo = .processInfo) -> AppInfo {
        let info = bundle.infoDictionary ?? [:]
        let v = processInfo.operatingSystemVersion
        return AppInfo(
            bundleID: bundle.bundleIdentifier ?? processInfo.processName,
            version: info["CFBundleShortVersionString"] as? String ?? "0",
            build: info["CFBundleVersion"] as? String ?? "0",
            platform: .current,
            osVersion: "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)",
            architecture: .current
        )
    }
}

extension Platform {
    public static var current: Platform {
        #if os(iOS)
        return .iOS
        #else
        return .macOS
        #endif
    }
}

extension Architecture {
    /// 바이너리가 실제로 돌고 있는 아키텍처. Rosetta로 도는 Intel 빌드는 x86_64.
    public static var current: Architecture {
        #if arch(arm64)
        return .arm64
        #else
        return .x86_64
        #endif
    }
}
