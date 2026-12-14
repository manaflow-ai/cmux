public import Foundation

/// Pure HTTP request builders and response parsers for direct cloud dictation
/// transcription via OpenAI Audio Transcriptions and Gemini `generateContent`.
public struct CloudDictationAPI {
    public init() {}
    public static let openAIPrimaryModel = "gpt-4o-mini-transcribe"
    public static let openAIFallbackModel = "whisper-1"
    public static let geminiModel = "gemini-2.5-flash"

    public static let geminiPrompt =
        "Transcribe the spoken audio verbatim. Return only the transcript text with natural punctuation and exact technical terms, nothing else. If there is no speech, return an empty string."

    /// Upper bound on WAV payload uploaded for cloud dictation (12 MiB ≈ 6.5 min of 16 kHz mono PCM),
    /// staying safely within OpenAI's 25 MB multipart cap and Gemini's 20 MB inline request cap.
    public static let maxAudioBytes = 12 * 1024 * 1024
    public static let requestTimeout: TimeInterval = 30

    private static let openAIURLString = "https://api.openai.com/v1/audio/transcriptions"
    private static let geminiBaseURLString = "https://generativelanguage.googleapis.com/v1beta/models"

    /// Replaces any occurrence of `secret` in `text` so logs and diagnostics can never expose an API key.
    public static func scrubSecret(_ text: String, secret: String) -> String {
        guard !secret.isEmpty else { return text }
        return text.replacingOccurrences(of: secret, with: "<redacted>")
    }

    /// Builds `POST https://api.openai.com/v1/audio/transcriptions` with `multipart/form-data`.
    public static func openAIRequest(
        audioWAV: Data,
        apiKey: String,
        model: String = openAIPrimaryModel,
        locale: Locale? = nil,
        boundary: String = "cmux-dictation-\(UUID().uuidString)"
    ) throws -> URLRequest {
        guard let url = URL(string: openAIURLString) else {
            throw DictationFailure.cloudTranscriptionFailed(.requestFailed, "Invalid OpenAI transcription endpoint")
        }
        var request = URLRequest(url: url, timeoutInterval: requestTimeout)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = multipartBody(
            audioWAV: audioWAV,
            model: model,
            language: iso639LanguageCode(from: locale),
            boundary: boundary
        )
        return request
    }

    /// Parses OpenAI's JSON transcription response (`{"text": "..."}`).
    public static func parseOpenAIResponse(data: Data, statusCode: Int, secret: String = "") throws -> String {
        guard (200..<300).contains(statusCode) else {
            throw httpFailure(provider: "OpenAI", statusCode: statusCode, data: data, secret: secret)
        }
        do {
            let reply = try JSONDecoder().decode(OpenAIReply.self, from: data)
            return reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            throw DictationFailure.cloudTranscriptionFailed(.requestFailed, "OpenAI returned an unreadable transcription response")
        }
    }

    /// Whether a failed primary OpenAI transcription request should retry once with `whisper-1`.
    /// Triggers on model-availability 404, 400, or model-specific 403 errors; never on general auth/billing/rate-limit/5xx.
    public static func shouldFallbackOpenAIModel(statusCode: Int, data: Data) -> Bool {
        if statusCode == 404 { return true }
        guard statusCode == 400 || statusCode == 403,
              let envelope = try? JSONDecoder().decode(APIErrorEnvelope.self, from: data),
              let error = envelope.error else {
            return false
        }
        let code = error.code?.lowercased() ?? ""
        let param = error.param?.lowercased() ?? ""
        let message = error.message?.lowercased() ?? ""
        if code == "model_not_found" { return true }
        if statusCode == 403 {
            return message.contains("model")
                && (message.contains("does not have access")
                    || message.contains("not found")
                    || message.contains("does not exist")
                    || message.contains("not available"))
        }
        return param == "model"
            || (message.contains("model")
                && (message.contains("not found")
                    || message.contains("does not exist")
                    || message.contains("not supported")
                    || message.contains("access")))
    }

    /// Builds `POST https://generativelanguage.googleapis.com/v1beta/models/<model>:generateContent`
    /// with inline base64 `audio/wav` and verbatim transcription instructions.
    public static func geminiRequest(
        audioWAV: Data,
        apiKey: String,
        model: String = geminiModel
    ) throws -> URLRequest {
        guard !model.isEmpty,
              model.unicodeScalars.allSatisfy({ $0.isASCII && ($0.properties.isAlphabetic || ($0.value >= 0x30 && $0.value <= 0x39) || $0 == "-" || $0 == "_" || $0 == ".") }),
              let encodedModel = model.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "\(geminiBaseURLString)/\(encodedModel):generateContent") else {
            throw DictationFailure.cloudTranscriptionFailed(.requestFailed, "Invalid Gemini transcription endpoint")
        }
        var request = URLRequest(url: url, timeoutInterval: requestTimeout)
        request.httpMethod = "POST"
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let payload = GeminiRequest(
            contents: [
                GeminiRequest.Content(
                    role: "user",
                    parts: [
                        .text(geminiPrompt),
                        .inlineData(mimeType: "audio/wav", data: audioWAV.base64EncodedString()),
                    ]
                )
            ],
            generationConfig: GeminiRequest.GenerationConfig(
                temperature: 0,
                thinkingConfig: GeminiRequest.ThinkingConfig(thinkingBudget: 0)
            )
        )
        do {
            request.httpBody = try JSONEncoder().encode(payload)
        } catch {
            throw DictationFailure.cloudTranscriptionFailed(.requestFailed, "Failed to encode Gemini transcription request")
        }
        return request
    }

    /// Parses Gemini's `generateContent` response, skipping reasoning parts, surfacing safety blocks, and trimming whitespace.
    public static func parseGeminiResponse(data: Data, statusCode: Int, secret: String = "") throws -> String {
        guard (200..<300).contains(statusCode) else {
            throw httpFailure(provider: "Gemini", statusCode: statusCode, data: data, secret: secret)
        }
        let reply: GeminiReply
        do {
            reply = try JSONDecoder().decode(GeminiReply.self, from: data)
        } catch {
            throw DictationFailure.cloudTranscriptionFailed(.requestFailed, "Gemini returned an unreadable transcription response")
        }
        if let blockReason = reply.promptFeedback?.blockReason, !blockReason.isEmpty {
            throw DictationFailure.cloudTranscriptionFailed(.contentBlocked, "Gemini blocked transcription (\(blockReason))")
        }
        guard let candidate = reply.candidates?.first else {
            return ""
        }
        let joined = (candidate.content?.parts ?? [])
            .filter { $0.thought != true }
            .compactMap(\.text)
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if joined.isEmpty, let finishReason = candidate.finishReason, Self.isBlockedFinishReason(finishReason) {
            throw DictationFailure.cloudTranscriptionFailed(.contentBlocked, "Gemini blocked transcription (\(finishReason))")
        }
        return joined
    }

    // MARK: - Helpers

    private static func isBlockedFinishReason(_ reason: String) -> Bool {
        let upper = reason.uppercased()
        return ["SAFETY", "RECITATION", "PROHIBITED_CONTENT", "BLOCKLIST", "SPII", "IMAGE_SAFETY"].contains(upper)
    }

    private static func multipartBody(audioWAV: Data, model: String, language: String?, boundary: String) -> Data {
        var body = Data()
        func append(_ string: String) { body.append(Data(string.utf8)) }

        append("--\(boundary)\r\n")
        append("Content-Disposition: form-data; name=\"model\"\r\n\r\n")
        append("\(model)\r\n")

        if let language {
            append("--\(boundary)\r\n")
            append("Content-Disposition: form-data; name=\"language\"\r\n\r\n")
            append("\(language)\r\n")
        }

        append("--\(boundary)\r\n")
        append("Content-Disposition: form-data; name=\"file\"; filename=\"dictation.wav\"\r\n")
        append("Content-Type: audio/wav\r\n\r\n")
        body.append(audioWAV)
        append("\r\n--\(boundary)--\r\n")
        return body
    }

    /// OpenAI accepts ISO 639-1 two-letter language codes (e.g. `en`, `ja`, `zh`).
    static func iso639LanguageCode(from locale: Locale?) -> String? {
        guard let code = locale?.language.languageCode?.identifier.lowercased(),
              code.count == 2,
              code.unicodeScalars.allSatisfy({ $0.value >= 0x61 && $0.value <= 0x7A }) else {
            return nil
        }
        return code
    }

    private static func httpFailure(
        provider: String,
        statusCode: Int,
        data: Data,
        secret: String
    ) -> DictationFailure {
        let envelope = try? JSONDecoder().decode(APIErrorEnvelope.self, from: data)
        let rawMessage = envelope?.error?.message?.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerMessage = rawMessage?.lowercased() ?? ""
        let status = envelope?.error?.status?.uppercased() ?? ""
        let summary: String
        if let rawMessage, !rawMessage.isEmpty {
            let scrubbed = scrubSecret(String(rawMessage.prefix(200)), secret: secret)
            summary = "\(provider) transcription failed (HTTP \(statusCode)): \(scrubbed)"
        } else {
            summary = "\(provider) transcription failed (HTTP \(statusCode))"
        }
        let kind: CloudDictationFailureKind
        if statusCode == 401
            || status == "UNAUTHENTICATED"
            || (statusCode == 403 && (lowerMessage.contains("api key") || status == "PERMISSION_DENIED"))
            || (statusCode == 400 && lowerMessage.contains("api key")) {
            kind = .invalidAPIKey
        } else if statusCode == 429 || status == "RESOURCE_EXHAUSTED" {
            kind = .rateLimited
        } else {
            kind = .requestFailed
        }
        return .cloudTranscriptionFailed(kind, summary)
    }

    // MARK: - Wire Models

    private struct OpenAIReply: Decodable {
        let text: String
    }

    private struct APIErrorEnvelope: Decodable {
        struct Body: Decodable {
            let message: String?
            let code: String?
            let param: String?
            let status: String?

            private enum CodingKeys: String, CodingKey {
                case message
                case code
                case param
                case status
            }

            init(from decoder: any Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                message = try container.decodeIfPresent(String.self, forKey: .message)
                param = try container.decodeIfPresent(String.self, forKey: .param)
                status = try container.decodeIfPresent(String.self, forKey: .status)
                if let stringCode = try? container.decodeIfPresent(String.self, forKey: .code) {
                    code = stringCode
                } else if let intCode = try? container.decodeIfPresent(Int.self, forKey: .code) {
                    code = String(intCode)
                } else {
                    code = nil
                }
            }
        }
        let error: Body?
    }

    private struct GeminiRequest: Encodable {
        struct Content: Encodable {
            let role: String
            let parts: [Part]
        }

        enum Part: Encodable {
            case text(String)
            case inlineData(mimeType: String, data: String)

            private enum CodingKeys: String, CodingKey {
                case text
                case inlineData = "inline_data"
            }

            private struct InlineData: Encodable {
                let mimeType: String
                let data: String
                private enum CodingKeys: String, CodingKey {
                    case mimeType = "mime_type"
                    case data
                }
            }

            func encode(to encoder: any Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                switch self {
                case .text(let value):
                    try container.encode(value, forKey: .text)
                case .inlineData(let mimeType, let data):
                    try container.encode(InlineData(mimeType: mimeType, data: data), forKey: .inlineData)
                }
            }
        }

        struct ThinkingConfig: Encodable {
            let thinkingBudget: Int
        }

        struct GenerationConfig: Encodable {
            let temperature: Double
            let thinkingConfig: ThinkingConfig
        }

        let contents: [Content]
        let generationConfig: GenerationConfig
    }

    private struct GeminiReply: Decodable {
        struct PromptFeedback: Decodable {
            let blockReason: String?
        }
        struct Candidate: Decodable {
            struct Content: Decodable {
                struct Part: Decodable {
                    let text: String?
                    let thought: Bool?
                }
                let parts: [Part]?
            }
            let content: Content?
            let finishReason: String?
        }
        let promptFeedback: PromptFeedback?
        let candidates: [Candidate]?
    }
}
