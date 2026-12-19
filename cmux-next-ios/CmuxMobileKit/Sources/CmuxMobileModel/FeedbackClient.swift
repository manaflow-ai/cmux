import CmuxEgress
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The app and device metadata sent with a feedback message.
public struct FeedbackAppMetadata: Equatable, Sendable {
    public var buildType: String
    public var appVersion: String
    public var appBuild: String
    public var bundleIdentifier: String
    public var osVersion: String
    public var localeIdentifier: String

    public init(buildType: String = "ios", appVersion: String = "", appBuild: String = "",
                bundleIdentifier: String = "", osVersion: String = "", localeIdentifier: String = "") {
        self.buildType = buildType
        self.appVersion = appVersion
        self.appBuild = appBuild
        self.bundleIdentifier = bundleIdentifier
        self.osVersion = osVersion
        self.localeIdentifier = localeIdentifier
    }

    /// The fields understood by `web/app/api/feedback/route.ts`.
    var fields: [(name: String, value: String)] {
        [
            ("buildType", buildType),
            ("appVersion", appVersion),
            ("appBuild", appBuild),
            ("bundleIdentifier", bundleIdentifier),
            ("osVersion", osVersion),
            ("locale", localeIdentifier),
        ]
    }

    public static func current(bundle: Bundle = .main, processInfo: ProcessInfo = .processInfo) -> FeedbackAppMetadata {
        let info = bundle.infoDictionary ?? [:]
        return FeedbackAppMetadata(
            appVersion: info["CFBundleShortVersionString"] as? String ?? "",
            appBuild: info["CFBundleVersion"] as? String ?? "",
            bundleIdentifier: bundle.bundleIdentifier ?? "",
            osVersion: processInfo.operatingSystemVersionString,
            localeIdentifier: Locale.preferredLanguages.first ?? Locale.current.identifier
        )
    }
}

public enum FeedbackSubmissionError: Error, Equatable, Sendable {
    case invalidEmail
    case emptyMessage
    case messageTooLong
    case invalidEndpoint
    case invalidResponse
    case rejected(statusCode: Int)
    case transport(URLError.Code)
}

/// Posts the same multipart feedback report as the Mac app to cmux.com's feedback route.
public struct FeedbackClient: Sendable {
    public typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    // The server validates JavaScript string lengths in UTF-16 code units.
    public static let messageLimit = 4_000
    public static let defaultEndpoint = URL(string: "https://cmux.com/api/feedback")!
    public static let egressTransport: Transport = { request in
        try await CmuxEgress.shared(site: "CmuxMobileModel.FeedbackClient").data(for: request)
    }

    private let endpoint: URL
    private let transport: Transport

    public init(endpoint: URL = FeedbackClient.defaultEndpoint, transport: @escaping Transport = FeedbackClient.egressTransport) {
        self.endpoint = endpoint
        self.transport = transport
    }

    public func submit(email: String, message: String, metadata: FeedbackAppMetadata = .current()) async throws {
        let request = try makeRequest(email: email, message: message, metadata: metadata)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await transport(request)
        } catch let error as URLError {
            throw FeedbackSubmissionError.transport(error.code)
        } catch {
            throw FeedbackSubmissionError.invalidResponse
        }
        guard let http = response as? HTTPURLResponse else { throw FeedbackSubmissionError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw FeedbackSubmissionError.rejected(statusCode: http.statusCode)
        }
        struct Receipt: Decodable { let ok: Bool }
        guard (try? JSONDecoder().decode(Receipt.self, from: data))?.ok == true else {
            throw FeedbackSubmissionError.invalidResponse
        }
    }

    public func makeRequest(email: String, message: String, metadata: FeedbackAppMetadata = .current()) throws -> URLRequest {
        guard endpoint.scheme == "https" || endpoint.scheme == "http", endpoint.host != nil else {
            throw FeedbackSubmissionError.invalidEndpoint
        }
        let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidEmail(trimmedEmail) else { throw FeedbackSubmissionError.invalidEmail }
        let trimmedMessage = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedMessage.isEmpty else { throw FeedbackSubmissionError.emptyMessage }
        guard trimmedMessage.utf16.count <= Self.messageLimit else { throw FeedbackSubmissionError.messageTooLong }

        let multipart = FeedbackMultipart()
        var request = URLRequest(url: endpoint, timeoutInterval: 60)
        request.httpMethod = "POST"
        request.setValue(multipart.contentType, forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = multipart.body(fields: [("email", trimmedEmail), ("message", trimmedMessage)] + metadata.fields)
        return request
    }

    public static func isValidEmail(_ raw: String) -> Bool {
        raw.utf16.count <= 320 && raw.range(
            of: #"^(?!\.)(?!.*\.\.)[A-Za-z0-9_+.'%-]*[A-Za-z0-9_+%-]@(?:[A-Za-z0-9][A-Za-z0-9-]*\.)+[A-Za-z]{2,}$"#,
            options: .regularExpression
        ) != nil
    }
}

private struct FeedbackMultipart: Sendable {
    let boundary = "Boundary-\(UUID().uuidString)"

    var contentType: String { "multipart/form-data; boundary=\(boundary)" }

    func body(fields: [(name: String, value: String)]) -> Data {
        var body = Data()
        for field in fields {
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"\(field.name)\"\r\n\r\n".utf8))
            body.append(Data(field.value.utf8))
            body.append(Data("\r\n".utf8))
        }
        body.append(Data("--\(boundary)--\r\n".utf8))
        return body
    }
}
