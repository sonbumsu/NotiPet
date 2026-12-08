import Foundation

/// HTTP 요청을 보내는 부분. 테스트에서는 가짜로 바꿔 끼운다.
protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

struct URLSessionTransport: HTTPTransport {
    /// 쿠키·캐시를 남기지 않는 세션
    static let session = URLSession(configuration: .ephemeral)

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await Self.session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
    }
}

/// 수집 요청을 보낸 결과. 대기열에서 지울지, 나중에 다시 보낼지를 정한다.
enum UploadResult: Equatable, Sendable {
    /// 202. 대기열에서 지운다.
    case accepted
    /// 400. 다시 보내도 똑같이 거절되므로 대기열에서 지운다.
    case rejected
    /// 401. 키가 틀림. 대기열은 남기고 이번 실행에서는 더 보내지 않는다 (키를 고친 새 버전이 보낸다).
    case unauthorized
    /// 429·5xx·네트워크 오류. 남겨 두고 나중에 다시 보낸다. 서버가 `Retry-After`를 주면 그 초.
    case retryLater(after: TimeInterval?)
}

/// 새 버전 확인 오류
public enum UpdateCheckError: Error, Equatable, Sendable {
    /// `Lighthouse.start(_:)`를 먼저 불러야 해요.
    case notStarted
    /// 수집용 키가 틀렸어요.
    case unauthorized
    /// 서버에 등록되지 않은 앱이에요 (`App register-app`).
    case appNotRegistered
    /// 요청이 너무 많아요. 이 초 뒤에 다시 시도하세요.
    case rateLimited(retryAfter: TimeInterval?)
    case unexpectedStatus(Int)
}

/// 등대 서버의 수집 API (api/openapi.yaml 의 ingest 태그)
struct APIClient: Sendable {
    let endpoint: URL
    let ingestKey: String
    let transport: any HTTPTransport

    static let userAgent = "LighthouseSDK/\(Lighthouse.sdkVersion)"

    func postEvents(_ batch: EventBatch) async -> UploadResult {
        await upload(path: "v1/events", body: batch)
    }

    func postCrash(_ report: CrashReport) async -> UploadResult {
        await upload(path: "v1/crashes", body: report)
    }

    /// 새 버전이 있으면 그 정보, 이미 최신이면 nil.
    func latestRelease(for app: AppInfo) async throws -> ReleaseInfo? {
        var components = URLComponents(
            url: url("v1/apps/\(app.bundleID)/releases/latest"), resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "platform", value: app.platform.rawValue),
            URLQueryItem(name: "architecture", value: app.architecture.rawValue),
            URLQueryItem(name: "currentVersion", value: app.version),
        ]
        let request = makeRequest(url: components.url!, method: "GET")
        let (data, response) = try await transport.send(request)
        switch response.statusCode {
        case 200: return try Lighthouse.makeDecoder().decode(ReleaseInfo.self, from: data)
        case 204: return nil
        case 401: throw UpdateCheckError.unauthorized
        case 404: throw UpdateCheckError.appNotRegistered
        case 429: throw UpdateCheckError.rateLimited(retryAfter: Self.retryAfter(response))
        default: throw UpdateCheckError.unexpectedStatus(response.statusCode)
        }
    }

    // MARK: -

    private func upload(path: String, body: some Encodable) async -> UploadResult {
        var request = makeRequest(url: url(path), method: "POST")
        do {
            request.httpBody = try Lighthouse.makeEncoder().encode(body)
        } catch {
            return .rejected
        }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let response: HTTPURLResponse
        do {
            (_, response) = try await transport.send(request)
        } catch {
            return .retryLater(after: nil)
        }
        return Self.classify(response)
    }

    static func classify(_ response: HTTPURLResponse) -> UploadResult {
        switch response.statusCode {
        case 200..<300: .accepted
        case 401, 403: .unauthorized
        case 429: .retryLater(after: retryAfter(response))
        case 400..<500: .rejected
        default: .retryLater(after: nil)
        }
    }

    static func retryAfter(_ response: HTTPURLResponse) -> TimeInterval? {
        response.value(forHTTPHeaderField: "Retry-After")
            .flatMap { TimeInterval($0.trimmingCharacters(in: .whitespaces)) }
            .filter { $0 >= 0 }
    }

    private func url(_ path: String) -> URL {
        endpoint.appending(path: path)
    }

    private func makeRequest(url: URL, method: String) -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = method
        request.setValue(ingestKey, forHTTPHeaderField: "X-Lighthouse-Key")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        return request
    }
}

private extension Optional {
    func filter(_ isIncluded: (Wrapped) -> Bool) -> Wrapped? {
        flatMap { isIncluded($0) ? $0 : nil }
    }
}
