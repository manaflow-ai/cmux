import CmuxNextDictation
import Foundation
import Testing

@Suite
nonisolated struct CloudDictationTranscriberTests {
    private static let testWAV = Data("RIFF\u{24}\u{00}\u{00}\u{00}WAVEfmt ".utf8)

    private static func httpResponse(url: URL, status: Int) throws -> HTTPURLResponse {
        try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil))
    }

    // MARK: - OpenAI Request & Response

    @Test func openAIRequestBuildsMultipartWithModelLanguageAndWAV() throws {
        let request = try CloudDictationAPI.openAIRequest(
            audioWAV: Self.testWAV,
            apiKey: "sk-test-1234567890abcdef",
            model: CloudDictationAPI.openAIPrimaryModel,
            locale: Locale(identifier: "en_US"),
            boundary: "test-boundary"
        )
        #expect(request.url?.absoluteString == "https://api.openai.com/v1/audio/transcriptions")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-test-1234567890abcdef")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "multipart/form-data; boundary=test-boundary")

        let body = try #require(request.httpBody)
        let text = String(decoding: body, as: UTF8.self)
        #expect(text.contains("name=\"model\"\r\n\r\ngpt-4o-mini-transcribe\r\n"))
        #expect(text.contains("name=\"language\"\r\n\r\nen\r\n"))
        #expect(text.contains("name=\"file\"; filename=\"dictation.wav\"\r\nContent-Type: audio/wav\r\n\r\n"))
        #expect(body.range(of: Self.testWAV) != nil)
        #expect(text.hasSuffix("\r\n--test-boundary--\r\n"))
    }

    @Test func openAIResponseParsesTrimmedEmptyErrorsAndScrubsSecret() throws {
        let ok = try CloudDictationAPI.parseOpenAIResponse(
            data: Data(#"{"text":"  fix the build, please. \n"}"#.utf8),
            statusCode: 200
        )
        #expect(ok == "fix the build, please.")

        let empty = try CloudDictationAPI.parseOpenAIResponse(
            data: Data(#"{"text":"   "}"#.utf8),
            statusCode: 200
        )
        #expect(empty.isEmpty)

        let secret = "sk-secret-key-echoed-987654"
        #expect(throws: DictationFailure.cloudTranscriptionFailed(
            .invalidAPIKey,
            "OpenAI transcription failed (HTTP 401): Incorrect API key provided: <redacted>"
        )) {
            try CloudDictationAPI.parseOpenAIResponse(
                data: Data("{\"error\":{\"message\":\"Incorrect API key provided: \(secret)\"}}".utf8),
                statusCode: 401,
                secret: secret
            )
        }

        #expect(throws: DictationFailure.self) {
            try CloudDictationAPI.parseOpenAIResponse(data: Data("not-json".utf8), statusCode: 200)
        }
    }

    @Test func openAIFallbackPredicateMatchesModelErrorsIncluding403AccessOnly() {
        #expect(CloudDictationAPI.shouldFallbackOpenAIModel(statusCode: 404, data: Data()))
        #expect(CloudDictationAPI.shouldFallbackOpenAIModel(
            statusCode: 400,
            data: Data(#"{"error":{"code":"model_not_found","message":"The model does not exist"}}"#.utf8)
        ))
        #expect(CloudDictationAPI.shouldFallbackOpenAIModel(
            statusCode: 403,
            data: Data(#"{"error":{"code":"model_not_found","message":"Project does not have access to model gpt-4o-mini-transcribe"}}"#.utf8)
        ))
        #expect(!CloudDictationAPI.shouldFallbackOpenAIModel(
            statusCode: 403,
            data: Data(#"{"error":{"code":"insufficient_quota","message":"Account billing is inactive"}}"#.utf8)
        ))
        #expect(!CloudDictationAPI.shouldFallbackOpenAIModel(
            statusCode: 401,
            data: Data(#"{"error":{"code":"invalid_api_key","message":"Invalid key"}}"#.utf8)
        ))
        #expect(!CloudDictationAPI.shouldFallbackOpenAIModel(statusCode: 429, data: Data()))
        #expect(!CloudDictationAPI.shouldFallbackOpenAIModel(statusCode: 500, data: Data()))
    }

    // MARK: - Gemini Request & Response

    @Test func geminiRequestEncodesHeaderPromptAndInlineBase64WAV() throws {
        let request = try CloudDictationAPI.geminiRequest(
            audioWAV: Self.testWAV,
            apiKey: "AIzaSyTestKey1234567890"
        )
        #expect(
            request.url?.absoluteString
                == "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent"
        )
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "x-goog-api-key") == "AIzaSyTestKey1234567890")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")

        let body = try #require(request.httpBody)
        let root = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let contents = try #require(root["contents"] as? [[String: Any]])
        let parts = try #require(contents.first?["parts"] as? [[String: Any]])
        #expect(parts.count == 2)
        #expect(parts.first?["text"] as? String == CloudDictationAPI.geminiPrompt)
        let inline = try #require(parts.last?["inline_data"] as? [String: Any])
        #expect(inline["mime_type"] as? String == "audio/wav")
        #expect(inline["data"] as? String == Self.testWAV.base64EncodedString())

        #expect(throws: DictationFailure.self) {
            _ = try CloudDictationAPI.geminiRequest(audioWAV: Self.testWAV, apiKey: "AIzaSyTest", model: "../bad")
        }
    }

    @Test func geminiResponseHandlesIntegerErrorCodesThoughtsAndSafetyBlocks() throws {
        let json = #"{"candidates":[{"content":{"parts":[{"text":"internal reasoning","thought":true},{"text":"  hello "},{"text":"cmux! \n"}]}}]}"#
        let parsed = try CloudDictationAPI.parseGeminiResponse(data: Data(json.utf8), statusCode: 200)
        #expect(parsed == "hello cmux!")

        let empty = try CloudDictationAPI.parseGeminiResponse(data: Data(#"{"candidates":[]}"#.utf8), statusCode: 200)
        #expect(empty.isEmpty)

        // Exact Google API error shape with integer `code` and `status`.
        let google403 = #"{"error":{"code":403,"message":"API key not valid.","status":"PERMISSION_DENIED"}}"#
        #expect(throws: DictationFailure.cloudTranscriptionFailed(
            .invalidAPIKey,
            "Gemini transcription failed (HTTP 403): API key not valid."
        )) {
            try CloudDictationAPI.parseGeminiResponse(data: Data(google403.utf8), statusCode: 403)
        }

        // Safety-blocked responses throw .contentBlocked instead of silently returning empty text.
        #expect(throws: DictationFailure.cloudTranscriptionFailed(
            .contentBlocked,
            "Gemini blocked transcription (SAFETY)"
        )) {
            try CloudDictationAPI.parseGeminiResponse(
                data: Data(#"{"promptFeedback":{"blockReason":"SAFETY"}}"#.utf8),
                statusCode: 200
            )
        }
        #expect(throws: DictationFailure.cloudTranscriptionFailed(
            .contentBlocked,
            "Gemini blocked transcription (RECITATION)"
        )) {
            try CloudDictationAPI.parseGeminiResponse(
                data: Data(#"{"candidates":[{"finishReason":"RECITATION"}]}"#.utf8),
                statusCode: 200
            )
        }
    }

    // MARK: - Credential Redaction & Resolution

    @Test func credentialRedactsSecretAndStorePrioritizesEnvThenKeychain() async {
        let secret = "sk-super-secret-value-1234567890"
        let credential = CloudDictationCredential(provider: .openAI, apiKey: secret)
        #expect(!credential.description.contains(secret))
        #expect(!credential.debugDescription.contains(secret))

        let store = SystemCloudDictationCredentialStore(
            environment: {
                [
                    "OPENAI_API_KEY": "sk-env-openai-key-1234567890",
                    "GOOGLE_API_KEY": "AIzaSyGoogleFallbackKey12345",
                ]
            },
            keychainSaved: { [.gemini] },
            keychainRead: { provider in
                provider == .gemini ? "AIzaSyKeychainGemini123456" : nil
            }
        )
        #expect(await store.availableProviders() == [.openAI, .gemini])
        #expect(await store.credential(for: .openAI)?.apiKey == "sk-env-openai-key-1234567890")
        #expect(await store.credential(for: .gemini)?.apiKey == "AIzaSyGoogleFallbackKey12345")

        let keychainOnly = SystemCloudDictationCredentialStore(
            environment: { ["OPENAI_API_KEY": "too-short"] },
            keychainSaved: { [.gemini] },
            keychainRead: { provider in
                provider == .gemini ? "AIzaSyKeychainOnly123456789" : nil
            }
        )
        #expect(await keychainOnly.availableProviders() == [.gemini])
        #expect(await keychainOnly.credential(for: .openAI) == nil)
        #expect(await keychainOnly.credential(for: .gemini)?.apiKey == "AIzaSyKeychainOnly123456789")
    }

    // MARK: - DictationSession End-to-End & Reentrancy

    @Test @MainActor func sessionEndToEndOpenAIFallbackAndGemini() async throws {
        let requests = RequestRecorder()
        let openAITranscriber = CloudDictationTranscriber(
            credential: CloudDictationCredential(provider: .openAI, apiKey: "sk-live-test-key-1234567890"),
            audioCapture: SyntheticCloudCapture(sampleCount: 16_000),
            sendRequest: { request in
                let callIndex = await requests.record(request)
                let url = try #require(request.url)
                if callIndex == 1 {
                    return (
                        Data(#"{"error":{"code":"model_not_found","message":"model not found"}}"#.utf8),
                        try Self.httpResponse(url: url, status: 404)
                    )
                }
                return (
                    Data(#"{"text":"ship cloud dictation"}"#.utf8),
                    try Self.httpResponse(url: url, status: 200)
                )
            }
        )

        var phases: [DictationPhase] = []
        var finalUpdate: DictationUpdate?
        let session = DictationSession(authorizer: AuthorizedStub(), makeTranscriber: { _ in openAITranscriber })
        session.onUpdate = { update in
            phases.append(update.phase)
            if update.phase == .idle { finalUpdate = update }
        }
        session.start()
        try await waitUntil { session.phase == .listening }
        session.stop()
        try await waitUntil { session.phase == .idle }

        #expect(phases.contains(.listening))
        #expect(phases.contains(.finalizing))
        #expect(finalUpdate?.text == "ship cloud dictation")
        #expect(finalUpdate?.cancelled == false)
        #expect(!session.holdsResources)

        let recorded = await requests.all()
        #expect(recorded.count == 2)
        let firstBody = String(decoding: recorded.first?.httpBody ?? Data(), as: UTF8.self)
        let secondBody = String(decoding: recorded.last?.httpBody ?? Data(), as: UTF8.self)
        #expect(firstBody.contains("gpt-4o-mini-transcribe"))
        #expect(secondBody.contains("whisper-1"))

        let geminiTranscriber = CloudDictationTranscriber(
            credential: CloudDictationCredential(provider: .gemini, apiKey: "AIzaSyGeminiTest1234567890"),
            audioCapture: SyntheticCloudCapture(sampleCount: 16_000),
            sendRequest: { request in
                let url = try #require(request.url)
                let body = Data(#"{"candidates":[{"content":{"parts":[{"text":"  gemini transcribed this  "}]}}]}"#.utf8)
                return (body, try Self.httpResponse(url: url, status: 200))
            }
        )
        var geminiText = ""
        let geminiSession = DictationSession(authorizer: AuthorizedStub(), makeTranscriber: { _ in geminiTranscriber })
        geminiSession.onUpdate = { if $0.phase == .idle { geminiText = $0.text } }
        geminiSession.start()
        try await waitUntil { geminiSession.phase == .listening }
        geminiSession.stop()
        try await waitUntil { geminiSession.phase == .idle }
        #expect(geminiText == "gemini transcribed this")
        #expect(!geminiSession.holdsResources)
    }

    @Test @MainActor func cancelDropsAudioWithoutUploadAndAbortsInFlightRequest() async throws {
        let idleRequests = RequestRecorder()
        let transcriber1 = CloudDictationTranscriber(
            credential: CloudDictationCredential(provider: .openAI, apiKey: "sk-cancel-test-1234567890"),
            audioCapture: SyntheticCloudCapture(sampleCount: 16_000),
            sendRequest: { request in
                _ = await idleRequests.record(request)
                let url = try #require(request.url)
                return (Data(#"{"text":"should not upload"}"#.utf8), try Self.httpResponse(url: url, status: 200))
            }
        )
        let session1 = DictationSession(authorizer: AuthorizedStub(), makeTranscriber: { _ in transcriber1 })
        session1.start()
        try await waitUntil { session1.phase == .listening }
        session1.cancel()
        #expect(session1.phase == .idle)
        #expect(!session1.holdsResources)
        #expect(await idleRequests.all().isEmpty)

        let inFlight = InFlightGate()
        let transcriber2 = CloudDictationTranscriber(
            credential: CloudDictationCredential(provider: .gemini, apiKey: "AIzaSyCancelInFlight123456"),
            audioCapture: SyntheticCloudCapture(sampleCount: 16_000),
            sendRequest: { request in
                try await inFlight.waitForCancellation()
                let url = try #require(request.url)
                return (Data(#"{"candidates":[]}"#.utf8), try Self.httpResponse(url: url, status: 200))
            }
        )
        var updates: [DictationUpdate] = []
        let session2 = DictationSession(authorizer: AuthorizedStub(), makeTranscriber: { _ in transcriber2 })
        session2.onUpdate = { updates.append($0) }
        session2.start()
        try await waitUntil { session2.phase == .listening }
        session2.stop()
        try await waitUntil { await inFlight.started }
        session2.cancel()
        try await waitUntil { await inFlight.cancelled }
        #expect(session2.phase == .idle)
        #expect(updates.last?.cancelled == true)
        #expect(updates.last?.text == "")
        #expect(!session2.holdsResources)
    }

    @Test @MainActor func cancelDuringAudioStartStopsCaptureSoMicNeverLeaks() async throws {
        let capture = SuspendingStartCapture()
        let transcriber = CloudDictationTranscriber(
            credential: CloudDictationCredential(provider: .openAI, apiKey: "sk-reentrant-test-123456789"),
            audioCapture: capture,
            sendRequest: { request in
                let url = try #require(request.url)
                return (Data(#"{"text":""}"#.utf8), try Self.httpResponse(url: url, status: 200))
            }
        )
        let startTask = Task<Void, any Error> {
            _ = try await transcriber.transcribe(locale: Locale(identifier: "en_US"))
        }
        try await waitUntil { await capture.startEntered }
        await transcriber.cancelTranscribing()
        await capture.releaseStart()
        do {
            _ = try await startTask.value
            Issue.record("Expected CancellationError when cancelled during audio startup")
        } catch is CancellationError {
            // Expected.
        }
        #expect(await capture.stopCount >= 1)
    }

    @Test @MainActor func httpFailureAndSilentRecordingHandleCleanly() async throws {
        let failingTranscriber = CloudDictationTranscriber(
            credential: CloudDictationCredential(provider: .openAI, apiKey: "sk-fail-test-key-1234567890"),
            audioCapture: SyntheticCloudCapture(sampleCount: 16_000),
            sendRequest: { request in
                let url = try #require(request.url)
                return (
                    Data(#"{"error":{"message":"Quota exceeded"}}"#.utf8),
                    try Self.httpResponse(url: url, status: 429)
                )
            }
        )
        let session = DictationSession(authorizer: AuthorizedStub(), makeTranscriber: { _ in failingTranscriber })
        session.start()
        try await waitUntil { session.phase == .listening }
        session.stop()
        try await waitUntil { session.phase.isStartable }

        guard case .failed(.cloudTranscriptionFailed(.rateLimited, let reason)) = session.phase else {
            Issue.record("Expected cloudTranscriptionFailed(.rateLimited), got \(session.phase)")
            return
        }
        #expect(reason.contains("429"))
        #expect(reason.contains("Quota exceeded"))
        #expect(!session.holdsResources)

        let silentRequests = RequestRecorder()
        let silentTranscriber = CloudDictationTranscriber(
            credential: CloudDictationCredential(provider: .gemini, apiKey: "AIzaSySilentTest1234567890"),
            audioCapture: SyntheticCloudCapture(sampleCount: 0),
            sendRequest: { request in
                _ = await silentRequests.record(request)
                let url = try #require(request.url)
                return (Data(#"{"candidates":[]}"#.utf8), try Self.httpResponse(url: url, status: 200))
            }
        )
        let silentSession = DictationSession(authorizer: AuthorizedStub(), makeTranscriber: { _ in silentTranscriber })
        silentSession.start()
        try await waitUntil { silentSession.phase == .listening }
        silentSession.stop()
        try await waitUntil { silentSession.phase == .idle }
        #expect(await silentRequests.all().isEmpty)
        #expect(!silentSession.holdsResources)
    }

    @Test @MainActor func cloudUploadTimeoutTransitionsToFailedTimedOut() async throws {
        let gate = InFlightGate()
        let transcriber = CloudDictationTranscriber(
            credential: CloudDictationCredential(provider: .openAI, apiKey: "sk-timeout-test-1234567890"),
            audioCapture: SyntheticCloudCapture(sampleCount: 16_000),
            flushDeadline: .milliseconds(50),
            sendRequest: { request in
                try await gate.waitForCancellation()
                let url = try #require(request.url)
                return (Data(#"{"text":""}"#.utf8), try Self.httpResponse(url: url, status: 200))
            }
        )
        let session = DictationSession(authorizer: AuthorizedStub(), makeTranscriber: { _ in transcriber })
        session.start()
        try await waitUntil { session.phase == .listening }
        session.stop()
        try await waitUntil { session.phase.isStartable }
        try await waitUntil { await gate.cancelled }

        guard case .failed(.cloudTranscriptionFailed(.timedOut, _)) = session.phase else {
            Issue.record("Expected cloudTranscriptionFailed(.timedOut), got \(session.phase)")
            return
        }
        #expect(!session.holdsResources)
    }

    @MainActor private func waitUntil(_ condition: () async -> Bool) async throws {
        for _ in 0..<300 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await condition())
    }

    private nonisolated struct AuthorizedStub: DictationAuthorizing {
        func microphoneAuthorization() async -> DictationAuthorizationStatus { .authorized }
        func requestMicrophoneAuthorization() async -> Bool { true }
        func speechRecognitionAuthorization() async -> DictationAuthorizationStatus { .authorized }
        func requestSpeechRecognitionAuthorization() async -> Bool { true }
    }

    private actor SyntheticCloudCapture: CloudDictationAudioCapturing {
        let sampleCount: Int
        init(sampleCount: Int) { self.sampleCount = sampleCount }

        func start(levelMeter: DictationAudioLevelMeter?, recording: DictationAudioRecording) async throws {
            guard sampleCount > 0 else { return }
            let samples = [Float](repeating: 0.25, count: sampleCount)
            samples.withUnsafeBufferPointer { recording.append($0, sampleRate: 16_000) }
            levelMeter?.update(rms: 0.25)
        }

        func stop() async {}
    }

    private actor SuspendingStartCapture: CloudDictationAudioCapturing {
        private(set) var startEntered = false
        private(set) var stopCount = 0
        private var released = false
        private var continuation: CheckedContinuation<Void, Never>?

        func start(levelMeter: DictationAudioLevelMeter?, recording: DictationAudioRecording) async throws {
            startEntered = true
            guard !released else { return }
            await withCheckedContinuation { continuation in
                if released {
                    continuation.resume()
                } else {
                    self.continuation = continuation
                }
            }
        }

        func releaseStart() {
            released = true
            continuation?.resume()
            continuation = nil
        }

        func stop() async { stopCount += 1 }
    }

    private actor RequestRecorder {
        private var items: [URLRequest] = []
        func record(_ request: URLRequest) -> Int {
            items.append(request)
            return items.count
        }
        func all() -> [URLRequest] { items }
    }

    private actor InFlightGate {
        private(set) var started = false
        private(set) var cancelled = false
        private var continuation: CheckedContinuation<Void, any Error>?

        func waitForCancellation() async throws {
            started = true
            if cancelled { throw CancellationError() }
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    if cancelled {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        self.continuation = continuation
                    }
                }
            } onCancel: {
                Task { await self.markCancelled() }
            }
        }

        private func markCancelled() {
            cancelled = true
            continuation?.resume(throwing: CancellationError())
            continuation = nil
        }
    }
}
