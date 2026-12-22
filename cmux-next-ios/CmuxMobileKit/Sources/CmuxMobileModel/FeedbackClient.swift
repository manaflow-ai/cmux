import CmuxEgress
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if os(iOS)
import Darwin
#endif

/// The app and device metadata sent with a feedback message.
///
/// All fields have safe, empty defaults. The values are diagnostic context only
/// and never include message content, logs, paths, tokens, or account secrets.
public struct FeedbackAppMetadata: Equatable, Sendable {
    /// The distribution channel, for example `ios`, `beta`, or `internal`.
    public var buildType: String
    public var appVersion: String
    public var appBuild: String
    public var bundleIdentifier: String
    /// The running iOS version (for example `iOS 27.2`).
    public var osVersion: String
    public var deviceModel: String
    public var localeIdentifier: String
    /// The version reported by the paired Mac, when one is connected.
    public var pairedMacAppVersion: String
    /// A short connection state such as `connected`, `offline`, or `unknown`.
    public var connectionState: String
    /// Recent non-content error identifiers. Keep this list small and redact before constructing metadata.
    public var recentErrorCodes: [String]
    /// Safe display dimensions, such as `393x852 @3x`.
    public var displayInfo: String

    public init(
        buildType: String = "ios",
        appVersion: String = "",
        appBuild: String = "",
        bundleIdentifier: String = "",
        osVersion: String = "",
        deviceModel: String = "",
        localeIdentifier: String = "",
        pairedMacAppVersion: String = "",
        connectionState: String = "",
        recentErrorCodes: [String] = [],
        displayInfo: String = ""
    ) {
        self.buildType = buildType
        self.appVersion = appVersion
        self.appBuild = appBuild
        self.bundleIdentifier = bundleIdentifier
        self.osVersion = osVersion
        self.deviceModel = deviceModel
        self.localeIdentifier = localeIdentifier
        self.pairedMacAppVersion = pairedMacAppVersion
        self.connectionState = connectionState
        self.recentErrorCodes = recentErrorCodes
        self.displayInfo = displayInfo
    }

    /// A host can omit the application version. Neither its own hostd release
    /// nor the terminal daemon’s identify.version describes the Mac app bundle.
    public static func macAppVersion(fromHostReply reply: [String: Any]?) -> String? {
        guard let version = reply?["app_version"] as? String,
              version.wholeMatch(of: /[0-9]{1,8}(?:\.[0-9]{1,8}){1,3}/) != nil else { return nil }
        return version
    }

    /// A user-readable version with the build number when both are available.
    public var versionDisplay: String {
        switch (appVersion.isEmpty, appBuild.isEmpty) {
        case (false, false): "\(appVersion) (\(appBuild))"
        case (false, true): appVersion
        case (true, false): "build \(appBuild)"
        case (true, true): "unknown"
        }
    }

    /// The fields understood by `web/app/api/feedback/route.ts`.
    ///
    /// Values are sanitized at the boundary so metadata cannot create a new
    /// multipart header or accidentally include control characters.
    var fields: [(name: String, value: String)] {
        [
            ("buildType", buildType),
            ("channel", buildType),
            ("appVersion", appVersion),
            ("appBuild", appBuild),
            ("bundleIdentifier", bundleIdentifier),
            ("osVersion", osVersion),
            ("iosVersion", osVersion),
            ("deviceModel", deviceModel),
            ("locale", localeIdentifier),
            ("pairedMacAppVersion", pairedMacAppVersion),
            ("connectionState", connectionState),
            ("recentErrorCodes", recentErrorCodes.joined(separator: ",")),
            ("displayInfo", displayInfo),
        ].map { ($0.0, Self.safe($0.1, limit: 400)) }
    }

    /// Non-empty metadata suitable for a confirmation/debug view.
    public var displayFields: [(name: String, value: String)] {
        fields.filter { !$0.value.isEmpty }
    }

    /// Builds metadata without requiring callers to know the bundle keys.
    public static func current(bundle: Bundle = .main, processInfo: ProcessInfo = .processInfo) -> FeedbackAppMetadata {
        let info = bundle.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? ""
        let build = info["CFBundleVersion"] as? String ?? ""
        let buildType = Self.buildType(for: bundle.bundleIdentifier ?? "")
        #if os(iOS)
        let model = Self.machineModel
        #else
        let model = ""
        #endif
        return FeedbackAppMetadata(
            buildType: buildType,
            appVersion: version,
            appBuild: build,
            bundleIdentifier: bundle.bundleIdentifier ?? "",
            osVersion: processInfo.operatingSystemVersionString,
            deviceModel: model,
            localeIdentifier: Locale.preferredLanguages.first ?? Locale.current.identifier
        )
    }

    static func buildType(for identifier: String) -> String {
        switch identifier {
        case "com.cmux.app": "ios"
        case "dev.cmux.app.internal": "ios-internal"
        case "com.cmux.app.beta", "dev.cmux.app.beta": "ios-beta"
        case let id where id.hasPrefix("dev.cmux.mobile"): "ios-dev"
        default: "ios"
        }
    }

    #if os(iOS)
    private static var machineModel: String {
        var size: size_t = 0
        guard sysctlbyname("hw.machine", nil, &size, nil, 0) == 0, size > 0 else {
            return ""
        }
        var value = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.machine", &value, &size, nil, 0) == 0 else {
            return ""
        }
        return String(decoding: value.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
    #endif

    private static func safe(_ value: String, limit: Int) -> String {
        let normalized = value
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
        return String(normalized.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F })
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .prefix(limit)
            .description
    }
}

/// A user-selected image/video included in a feedback report.
public struct FeedbackAttachment: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let data: Data
    public let fileName: String
    public let mimeType: String

    public init(id: UUID = UUID(), data: Data, fileName: String, mimeType: String) {
        self.id = id
        self.data = data
        self.fileName = fileName
        self.mimeType = mimeType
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
    case tooManyAttachments
    case attachmentTooLarge
    case totalAttachmentsTooLarge
    case unsupportedAttachmentType
}

/// Posts the same multipart feedback report as the Mac app to cmux.com's feedback route.
public struct FeedbackClient: Sendable {
    public typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    /// An upload transport receives the already encoded body, so callers can
    /// report byte progress without rebuilding the multipart payload.
    public typealias UploadTransport = @Sendable (URLRequest, Data, @escaping @Sendable (Double) -> Void) async throws -> (Data, URLResponse)
    public typealias ProgressHandler = @Sendable (Double) -> Void

    /// Keep reports useful for longer reproductions while bounding the multipart request.
    /// The web endpoint validates the same limit.
    public static let messageLimit = 12_000
    public static let maxAttachmentCount = 10
    public static let maxAttachmentBytes = 4 * 1024 * 1024
    public static let maxTotalAttachmentBytes = 4 * 1024 * 1024
    public static let defaultEndpoint = URL(string: "https://cmux.com/api/feedback")!
    public static let egressTransport: Transport = { request in
        try await CmuxEgress.shared(site: "CmuxMobileModel.FeedbackClient").data(for: request)
    }
    /// The production upload transport. It uses CmuxEgress's gated URLSession
    /// and reports the bytes URLSession has actually handed to the network.
    public static let egressUploadTransport: UploadTransport = { request, body, progress in
        let delegate = FeedbackUploadDelegate(progress: progress)
        let session = CmuxEgress.session(
            site: "CmuxMobileModel.FeedbackClient",
            configuration: .ephemeral,
            delegate: delegate,
            delegateQueue: nil
        )
        defer { session.finishTasksAndInvalidate() }
        var uploadRequest = request
        uploadRequest.httpBody = nil
        progress(0)
        let result = try await session.upload(for: uploadRequest, from: body, delegate: delegate)
        progress(1)
        return result
    }

    private let endpoint: URL
    private let transport: Transport
    private let uploadTransport: UploadTransport?

    public init(
        endpoint: URL = FeedbackClient.defaultEndpoint,
        transport: Transport? = nil,
        uploadTransport: UploadTransport? = nil
    ) {
        self.endpoint = endpoint
        self.transport = transport ?? FeedbackClient.egressTransport
        self.uploadTransport = uploadTransport ?? (transport == nil ? FeedbackClient.egressUploadTransport : nil)
    }

    public func submit(
        email: String,
        message: String,
        metadata: FeedbackAppMetadata = .current(),
        attachments: [FeedbackAttachment] = [],
        progress: ProgressHandler? = nil
    ) async throws {
        let request = try makeRequest(email: email, message: message, metadata: metadata, attachments: attachments)
        let data: Data
        let response: URLResponse
        do {
            if let uploadTransport {
                (data, response) = try await uploadTransport(request, request.httpBody ?? Data()) { value in
                    progress?(min(1, max(0, value)))
                }
            } else {
                progress?(0)
                (data, response) = try await transport(request)
                progress?(1)
            }
        } catch let error as URLError {
            throw FeedbackSubmissionError.transport(error.code)
        } catch let error as FeedbackSubmissionError {
            throw error
        } catch {
            throw FeedbackSubmissionError.invalidResponse
        }
        guard let http = response as? HTTPURLResponse else { throw FeedbackSubmissionError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw FeedbackSubmissionError.rejected(statusCode: http.statusCode)
        }
        // NSNumber can bridge a JSON 1 to true. Require a Boolean receipt before clearing a draft.
        struct Receipt: Decodable { let ok: Bool }
        guard let receipt = try? JSONDecoder().decode(Receipt.self, from: data), receipt.ok else {
            throw FeedbackSubmissionError.invalidResponse
        }
    }

    public func makeRequest(
        email: String,
        message: String,
        metadata: FeedbackAppMetadata = .current(),
        attachments: [FeedbackAttachment] = []
    ) throws -> URLRequest {
        guard endpoint.scheme == "https" || endpoint.scheme == "http", endpoint.host != nil else {
            throw FeedbackSubmissionError.invalidEndpoint
        }
        let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidEmail(trimmedEmail) else { throw FeedbackSubmissionError.invalidEmail }
        let trimmedMessage = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedMessage.isEmpty else { throw FeedbackSubmissionError.emptyMessage }
        guard trimmedMessage.utf16.count <= Self.messageLimit else { throw FeedbackSubmissionError.messageTooLong }
        try Self.validate(attachments)

        let multipart = FeedbackMultipart()
        var request = URLRequest(url: endpoint, timeoutInterval: 60)
        request.httpMethod = "POST"
        request.setValue(multipart.contentType, forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = multipart.body(
            fields: [("email", trimmedEmail), ("message", trimmedMessage)] + metadata.fields,
            attachments: attachments
        )
        return request
    }

    public static func isValidEmail(_ raw: String) -> Bool {
        let email = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return email.utf16.count <= 320 && email.range(
            of: #"^(?!\.)(?!.*\.\.)[A-Za-z0-9_+.'%-]*[A-Za-z0-9_+%-]@(?:[A-Za-z0-9][A-Za-z0-9-]*\.)+[A-Za-z]{2,}$"#,
            options: .regularExpression
        ) != nil
    }

    public static func validate(_ attachments: [FeedbackAttachment]) throws {
        guard attachments.count <= Self.maxAttachmentCount else { throw FeedbackSubmissionError.tooManyAttachments }
        var total = 0
        for attachment in attachments {
            guard Self.allowedMimeTypes.contains(attachment.mimeType.lowercased()) else {
                throw FeedbackSubmissionError.unsupportedAttachmentType
            }
            guard !attachment.data.isEmpty, attachment.data.count <= Self.maxAttachmentBytes else {
                throw FeedbackSubmissionError.attachmentTooLarge
            }
            total += attachment.data.count
            guard total <= Self.maxTotalAttachmentBytes else {
                throw FeedbackSubmissionError.totalAttachmentsTooLarge
            }
        }
    }

    private static let allowedMimeTypes: Set<String> = [
        "image/gif", "image/heic", "image/heif", "image/jpeg", "image/png", "image/tiff", "image/webp",
        "video/mp4", "video/quicktime", "video/webm", "video/x-m4v",
    ]
}

/// Bridges URLSession's byte-count callbacks into the async upload API.
private final class FeedbackUploadDelegate: NSObject, URLSessionTaskDelegate {
    private let progress: @Sendable (Double) -> Void

    init(progress: @escaping @Sendable (Double) -> Void) {
        self.progress = progress
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        guard totalBytesExpectedToSend > 0 else { return }
        progress(min(1, max(0, Double(totalBytesSent) / Double(totalBytesExpectedToSend))))
    }
}

struct FeedbackMultipart: Sendable {
    let boundary: String

    init(boundary: String = "Boundary-\(UUID().uuidString)") {
        self.boundary = boundary
    }

    var contentType: String { "multipart/form-data; boundary=\(boundary)" }

    func body(fields: [(name: String, value: String)], attachments: [FeedbackAttachment] = []) -> Data {
        var body = Data()
        for field in fields {
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"\(Self.safeHeader(field.name))\"\r\n\r\n".utf8))
            body.append(Data(field.value.utf8))
            body.append(Data("\r\n".utf8))
        }
        for attachment in attachments {
            let fileName = Self.safeHeader(attachment.fileName)
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"attachments\"; filename=\"\(fileName)\"\r\n".utf8))
            body.append(Data("Content-Type: \(Self.safeHeader(attachment.mimeType))\r\n\r\n".utf8))
            body.append(attachment.data)
            body.append(Data("\r\n".utf8))
        }
        body.append(Data("--\(boundary)--\r\n".utf8))
        return body
    }

    private static func safeHeader(_ value: String) -> String {
        value.unicodeScalars.filter { scalar in
            scalar.value >= 0x20 && scalar.value <= 0x7E && scalar != "\"" && scalar != "\\"
        }
            .map(String.init)
            .joined()
    }
}
