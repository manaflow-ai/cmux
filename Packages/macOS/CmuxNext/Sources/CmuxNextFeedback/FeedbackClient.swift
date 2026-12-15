import CmuxEgress
public import Foundation

/// Posts a report to the feedback route (``FeedbackSettings/defaultEndpoint``), which emails it to the team: the
/// same request cmux Classic's Send Feedback makes. `transport` sends it (a test records the request instead).
public nonisolated struct FeedbackClient: Sendable {
    /// Sends one request and returns the response.
    public typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    public let settings: FeedbackSettings
    private let environment: [String: String]
    private let transport: Transport

    public init(settings: FeedbackSettings = FeedbackSettings(),
                environment: [String: String] = ProcessInfo.processInfo.environment,
                transport: @escaping Transport = FeedbackClient.egressTransport) {
        self.settings = settings
        self.environment = environment
        self.transport = transport
    }

    /// The app's transport: a session the egress gate made (`docs/privacy.md` lists cmux.com and what the
    /// feedback route receives).
    public static let egressTransport: Transport = { request in
        try await CmuxEgress.shared(site: "CmuxNextFeedback.FeedbackClient").data(for: request)
    }

    /// Sends the draft (call ``FeedbackDraft/problem(_:)`` first). Off the main thread: it reads and compresses
    /// the images and videos before it posts.
    @concurrent
    public func submit(_ draft: FeedbackDraft, metadata: FeedbackAppMetadata) async throws(FeedbackSubmissionError) {
        let request = try await makeRequest(draft, metadata: metadata)
        let response: URLResponse
        do {
            (_, response) = try await transport(request)
        } catch let error as URLError {
            throw .transport(error.code)
        } catch {
            throw .invalidResponse
        }
        guard let http = response as? HTTPURLResponse else { throw .invalidResponse }
        guard (200..<300).contains(http.statusCode) else { throw .rejected(statusCode: http.statusCode) }
    }

    /// The POST: Classic's fields (email, message, then the app and Mac metadata) and the prepared attachments.
    @concurrent
    func makeRequest(_ draft: FeedbackDraft, metadata: FeedbackAppMetadata,
                     multipart: FeedbackMultipart = FeedbackMultipart()) async throws(FeedbackSubmissionError) -> URLRequest {
        guard let url = settings.endpointURL(environment: environment) else { throw .invalidEndpoint }
        let files = try await FeedbackImagePreparer(budget: settings.targetTotalAttachmentUploadBytes).prepare(draft.attachments)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue(multipart.contentType, forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let fields = [("email", draft.trimmedEmail), ("message", draft.trimmedMessage)] + metadata.fields
        request.httpBody = multipart.body(fields: fields, attachments: files)
        return request
    }
}
