public import Foundation
#if canImport(FoundationNetworking)
public import FoundationNetworking
#endif

/// What one upload came to.
public enum TelemetryUploadResult: Sendable, Equatable {
    /// `202`: the service took the batch. `rejected` records were refused one by one (a key the catalog
    /// does not list, free text); they are dropped with the batch, never retried.
    case accepted(rejected: Int)
    /// `400`, `413` or `422`: the service will never take this batch. Dropped.
    case refused
    /// No network, `401`, `429`, `5xx`, or any other answer: try again after the backoff.
    case retry
}

/// Sends batches to the mobile API and reads its remote dial.
public protocol TelemetryUploading: Sendable {
    /// Posts one request body. `authenticated`: send the signed-in account's bearer (the service derives
    /// the audience from it); false sends nothing identifying, only the install id in the body.
    func upload(_ body: Data, authenticated: Bool) async -> TelemetryUploadResult
    /// `GET /v1/health`'s `telemetry` object (the kill switch and sample dial); nil when it did not answer.
    func fetchPolicy() async -> TelemetryRemotePolicy?
}

/// ``TelemetryUploading`` over a `URLSession`: `POST {mobile-api}/v1/diagnostics/telemetry`.
///
/// The base URL, build-space header and token are the ones the app's `LiveAPI` uses.
public struct TelemetryURLSessionUploader: TelemetryUploading {
    public static let path = "v1/diagnostics/telemetry"

    private let baseURL: URL
    private let session: URLSession
    /// A Stack access token; `true` forces a refresh after a 401 (the same provider `LiveAPI` takes).
    private let token: @Sendable (_ forceRefresh: Bool) async throws -> String
    /// Adds what every request of this build carries (a dev build's `X-Cmux-Build-Space`).
    private let prepare: @Sendable (inout URLRequest) throws -> Void

    public init(baseURL: URL, session: URLSession,
                token: @escaping @Sendable (_ forceRefresh: Bool) async throws -> String,
                prepare: @escaping @Sendable (inout URLRequest) throws -> Void = { _ in }) {
        self.baseURL = baseURL
        self.session = session
        self.token = token
        self.prepare = prepare
    }

    /// The request, before its bearer.
    func makeRequest(_ body: Data) throws -> URLRequest {
        var request = URLRequest(url: baseURL.appending(path: Self.path))
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        try prepare(&request)
        return request
    }

    public func upload(_ body: Data, authenticated: Bool) async -> TelemetryUploadResult {
        guard var request = try? makeRequest(body) else { return .retry }
        // A rejected token (expired while the app slept) is refreshed once.
        for forceRefresh in authenticated ? [false, true] : [false] {
            if authenticated {
                guard let bearer = try? await token(forceRefresh) else { return .retry }
                request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
            }
            guard let (data, response) = try? await session.data(for: request),
                  let status = (response as? HTTPURLResponse)?.statusCode else { return .retry }
            if status == 401, authenticated, !forceRefresh { continue }
            return Self.result(status: status, data: data)
        }
        return .retry
    }

    /// `202 {accepted, rejected:[{id, reason}]}`; `400`, `413` and `422` are refusals; everything else retries.
    static func result(status: Int, data: Data) -> TelemetryUploadResult {
        switch status {
        case 200..<300:
            struct Reply: Decodable { var rejected: [Entry]? ; struct Entry: Decodable {} }
            return .accepted(rejected: (try? JSONDecoder().decode(Reply.self, from: data))?.rejected?.count ?? 0)
        case 400, 413, 422:
            return .refused
        default:
            return .retry
        }
    }

    public func fetchPolicy() async -> TelemetryRemotePolicy? {
        var request = URLRequest(url: baseURL.appending(path: "v1/health"))
        request.timeoutInterval = 10
        guard (try? prepare(&request)) != nil,
              let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return TelemetryRemotePolicy(healthBody: data)
    }
}
