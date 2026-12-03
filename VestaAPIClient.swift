//
//  VestaAPIClient.swift
//
//  Vesta 统一云端网络客户端（固定线上地址 https://vesta-v1.onrender.com）：
//  - 默认 30s 超时适配 Render 免费实例冷启动
//  - 幂等请求（GET 及经核实幂等的 POST）失败自动重试 1 次（指数退避）；非幂等操作（如自助解绑）绝不盲目重试
//  - 请求超过 3 秒未返回时自动通知 UI 展示“正在连接云端服务（首次唤醒约需 15–30 秒）…”
//  - 启动时后台静默预热 /api/public-config，不影响启动速度、不弹窗
//

import Combine
import Foundation

nonisolated enum VestaAPIError: LocalizedError, Sendable {
    case timedOut
    case offline
    case wakingUp
    case clientError(statusCode: Int, body: Data)
    case serverError(statusCode: Int, body: Data)
    case decodingFailed(String)
    case invalidResponse

    var isRetryable: Bool {
        switch self {
        case .timedOut, .wakingUp, .serverError:
            return true
        case .offline, .clientError, .decodingFailed, .invalidResponse:
            return false
        }
    }

    func userFacingMessage(_ language: AppLanguage = L10n.savedLanguage()) -> String {
        switch self {
        case .offline:
            return L10n.string(.authNetworkFailed, language: language)
        case .timedOut, .wakingUp:
            return language == .chinese
                ? "云端服务唤醒超时，请稍后再试。"
                : "Cloud service timed out while waking up. Please try again shortly."
        case .clientError(let status, _):
            if status == 401 {
                return language == .chinese ? "登录状态已过期，请重新登录。" : "Session expired. Please sign in again."
            }
            if status == 429 {
                return L10n.string(.deviceUnbindCooldown, language: language)
            }
            return language == .chinese ? "请求未能完成（错误码 \(status)）。" : "Request failed (HTTP \(status))."
        case .serverError(let status, _):
            return language == .chinese ? "云端服务暂时繁忙（HTTP \(status)），请稍后再试。" : "Cloud service is busy (HTTP \(status)). Try again shortly."
        case .decodingFailed, .invalidResponse:
            return language == .chinese ? "云端返回数据异常，请稍后再试。" : "Unexpected response from cloud service."
        }
    }

    var errorDescription: String? {
        userFacingMessage()
    }
}

nonisolated struct VestaAPIResponse: Sendable {
    let statusCode: Int
    let data: Data
}

/// 供 SwiftUI 订阅的云端唤醒慢请求状态（请求超过 3 秒未返回自动展示，完成后自动清除）。
@MainActor
final class VestaNetworkStatus: ObservableObject {
    static let shared = VestaNetworkStatus()

    @Published private(set) var isWakingService = false
    @Published private(set) var wakingBannerMessage = ""

    private var activeSlowRequests = 0

    private init() {}

    func beginSlowNotice() {
        activeSlowRequests += 1
        let isZH = L10n.savedLanguage() == .chinese
        wakingBannerMessage = isZH
            ? "正在连接云端服务（首次唤醒约需 15–30 秒）…"
            : "Connecting to cloud service (first wake-up may take 15–30s)…"
        if !isWakingService {
            isWakingService = true
        }
    }

    func endSlowNotice() {
        activeSlowRequests = max(0, activeSlowRequests - 1)
        if activeSlowRequests == 0 {
            isWakingService = false
            wakingBannerMessage = ""
        }
    }
}

/// Swift 6 并发安全的统一网络客户端。
actor VestaAPIClient {
    static let shared = VestaAPIClient()

    nonisolated static let baseURL = URL(string: "https://vesta-v1.onrender.com")!
    nonisolated static let defaultTimeout: TimeInterval = 30
    nonisolated static let slowNoticeThresholdNanoseconds: UInt64 = 3_000_000_000

    private let session: URLSession
    private var hasWarmedUp = false

    private init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = Self.defaultTimeout
        config.timeoutIntervalForResource = Self.defaultTimeout * 2
        config.waitsForConnectivity = false
        self.session = URLSession(configuration: config)
    }

    /// 启动时后台静默预热 Render 实例（失败不弹窗、不阻塞启动）。
    func warmUpInBackground() {
        guard !hasWarmedUp else { return }
        hasWarmedUp = true
        Task.detached(priority: .background) {
            do {
                _ = try await VestaAPIClient.shared.requestData(
                    path: "api/public-config",
                    method: "GET",
                    timeout: VestaAPIClient.defaultTimeout,
                    retryable: false,
                    notifySlowUI: false
                )
                print("[VestaAPIClient] Render backend warm-up succeeded.")
            } catch {
                print("[VestaAPIClient] Render backend warm-up deferred: \(error.localizedDescription)")
            }
        }
    }

    func requestJSON<T: Decodable & Sendable>(
        _ type: T.Type,
        path: String,
        method: String = "GET",
        bearerToken: String? = nil,
        jsonBody: Data? = nil,
        timeout: TimeInterval = defaultTimeout,
        retryable: Bool? = nil,
        notifySlowUI: Bool = true
    ) async throws -> T {
        let response = try await requestData(
            path: path,
            method: method,
            bearerToken: bearerToken,
            jsonBody: jsonBody,
            timeout: timeout,
            retryable: retryable,
            notifySlowUI: notifySlowUI
        )
        do {
            return try JSONDecoder().decode(T.self, from: response.data)
        } catch {
            throw VestaAPIError.decodingFailed(error.localizedDescription)
        }
    }

    func requestData(
        path: String,
        method: String = "GET",
        bearerToken: String? = nil,
        jsonBody: Data? = nil,
        timeout: TimeInterval = defaultTimeout,
        retryable: Bool? = nil,
        notifySlowUI: Bool = true
    ) async throws -> VestaAPIResponse {
        let canRetry = retryable ?? (method.uppercased() == "GET")
        let maxAttempts = canRetry ? 2 : 1

        let tracker = SlowNoticeGuard(enabled: notifySlowUI)
        await tracker.start()
        defer {
            Task { await tracker.finish() }
        }

        var lastError: VestaAPIError = .invalidResponse
        for attempt in 1...maxAttempts {
            do {
                let response = try await performOnce(
                    path: path,
                    method: method,
                    bearerToken: bearerToken,
                    jsonBody: jsonBody,
                    timeout: timeout
                )
                return response
            } catch let apiError as VestaAPIError {
                lastError = apiError
                if attempt < maxAttempts && apiError.isRetryable {
                    // 指数退避（第 1 次重试等待 1.5s）
                    let backoffNs: UInt64 = UInt64(1_500_000_000 * attempt)
                    try? await Task.sleep(nanoseconds: backoffNs)
                    continue
                }
                throw apiError
            } catch {
                let mapped = mapTransportError(error)
                lastError = mapped
                if attempt < maxAttempts && mapped.isRetryable {
                    let backoffNs: UInt64 = UInt64(1_500_000_000 * attempt)
                    try? await Task.sleep(nanoseconds: backoffNs)
                    continue
                }
                throw mapped
            }
        }
        throw lastError
    }

    private func performOnce(
        path: String,
        method: String,
        bearerToken: String?,
        jsonBody: Data?,
        timeout: TimeInterval
    ) async throws -> VestaAPIResponse {
        let cleanPath = path.hasPrefix("/") ? String(path.dropFirst()) : path
        let url = Self.baseURL.appending(path: cleanPath)
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method.uppercased()
        if let bearerToken, !bearerToken.isEmpty {
            request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        }
        if let jsonBody {
            request.httpBody = jsonBody
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw mapTransportError(error)
        }

        guard let http = response as? HTTPURLResponse else {
            throw VestaAPIError.invalidResponse
        }
        if (200...299).contains(http.statusCode) {
            return VestaAPIResponse(statusCode: http.statusCode, data: data)
        }
        if (400...499).contains(http.statusCode) {
            throw VestaAPIError.clientError(statusCode: http.statusCode, body: data)
        }
        if http.statusCode == 502 || http.statusCode == 503 || http.statusCode == 504 {
            throw VestaAPIError.wakingUp
        }
        throw VestaAPIError.serverError(statusCode: http.statusCode, body: data)
    }

    private func mapTransportError(_ error: Error) -> VestaAPIError {
        guard let urlError = error as? URLError else {
            return .invalidResponse
        }
        switch urlError.code {
        case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff, .cannotFindHost, .dnsLookupFailed:
            return .offline
        case .timedOut:
            return .timedOut
        case .cannotConnectToHost, .badServerResponse:
            return .wakingUp
        default:
            return .offline
        }
    }
}

/// 保证 3 秒慢请求提示在任意退出路径下严格成对 begin/end，不会泄漏计数器。
private actor SlowNoticeGuard {
    private let enabled: Bool
    private var didShow = false
    private var finished = false
    private var timerTask: Task<Void, Never>?

    init(enabled: Bool) {
        self.enabled = enabled
    }

    func start() {
        guard enabled else { return }
        timerTask = Task {
            try? await Task.sleep(nanoseconds: VestaAPIClient.slowNoticeThresholdNanoseconds)
            guard !Task.isCancelled else { return }
            await self.triggerIfStillRunning()
        }
    }

    private func triggerIfStillRunning() async {
        guard !finished, !didShow else { return }
        didShow = true
        await MainActor.run {
            VestaNetworkStatus.shared.beginSlowNotice()
        }
    }

    func finish() async {
        finished = true
        timerTask?.cancel()
        timerTask = nil
        if didShow {
            didShow = false
            await MainActor.run {
                VestaNetworkStatus.shared.endSlowNotice()
            }
        }
    }
}
