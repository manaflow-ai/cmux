public import Foundation

/// Errors thrown while staging attachments or constructing the `agy` terminal command.
public nonisolated enum AgyTerminalRerouteError: Error, Equatable, Sendable {
    case emptyPrompt
    case unsafeStagingPath
    case writeFailed(String)
}

/// `chat.rerouteToTerminal {text, cwd?, harness?, attachments?}`: reroutes a GUI agent chat
/// prompt (with any attached images or files) into a new terminal tab running `agy` in the same
/// workspace, and renames the old GUI chat tab so it is clearly marked unused.
public nonisolated struct AgentPaneAgyTerminalRerouteRequest: Equatable, Sendable {
    public static let method = "chat.rerouteToTerminal"
    public static let methods: Set<String> = [method]
    public static let defaultModel = "Gemini 4 Neon (High)"
    public static let unusedTabTitle = "UNUSED, moved to agy terminal"
    public static let maximumAttachments = 32
    public static let maximumPromptChars = 256_000
    /// Well below macOS's 1024-byte `MAX_CANON` PTY canonical line buffer (including `\r`).
    public static let maximumInlineTypedLineBytes = 900

    public nonisolated struct Attachment: Equatable, Sendable {
        public let name: String
        public let mimeType: String
        public let path: String?
        public let dataBase64: String?
        public let text: String?

        public init(name: String, mimeType: String = "", path: String? = nil, dataBase64: String? = nil, text: String? = nil) {
            self.name = name
            self.mimeType = mimeType
            self.path = path
            self.dataBase64 = dataBase64
            self.text = text
        }
    }

    public let text: String
    public let cwd: String?
    public let harness: String?
    public let attachments: [Attachment]

    public init(text: String, cwd: String? = nil, harness: String? = nil, attachments: [Attachment] = []) {
        self.text = text
        self.cwd = cwd
        self.harness = harness
        self.attachments = attachments
    }

    public init?(method: String, params: [String: Any]?) {
        guard method == Self.method, let params else { return nil }
        let rawText = (params["text"] as? String).map { String($0.prefix(Self.maximumPromptChars)) } ?? ""
        let cwd = (params["cwd"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let harness = (params["harness"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        var attachments: [Attachment] = []
        if let items = params["attachments"] as? [[String: Any]] {
            for item in items.prefix(Self.maximumAttachments) {
                let name = (item["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "attachment"
                let mimeType = item["mimeType"] as? String ?? ""
                let path = (item["path"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                let dataBase64 = (item["data"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                let text = (item["text"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                guard path != nil || dataBase64 != nil || text != nil else { continue }
                attachments.append(Attachment(name: name, mimeType: mimeType, path: path, dataBase64: dataBase64, text: text))
            }
        }
        guard !rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty else { return nil }
        self.init(text: rawText, cwd: cwd, harness: harness, attachments: attachments)
    }

    /// Handles a `chat.rerouteToTerminal` bridge request on `model`, checking the setting,
    /// local-chat scope, and real host user gesture (matching `shell.run`).
    @MainActor
    public func reply(in model: AgentPaneModel, userGesture: Bool) async -> [String: Any] {
        // The page's own `userGesture` flag is not trusted here: only a host-recorded gesture opens a terminal.
        _ = userGesture
        guard model.composer.reroutePromptsToAgyTerminal else {
            return AgentPaneReply.failure(code: "disabled", message: "Terminal prompt rerouting is turned off.")
        }
        guard !model.remoteChat else {
            return AgentPaneReply.failure(code: "unsupported", message: "Terminal prompt rerouting is only available for local chats.")
        }
        guard model.transport.gestures.consumeForSend() else {
            return AgentPaneReply.failure(code: AgentPaneTransportError.gestureRequired.rawValue,
                                          message: "A user action is required to open an agy terminal.",
                                          details: nil, retryable: nil, origin: "native")
        }
        guard let handler = model.onRerouteToAgyTerminal else {
            return AgentPaneReply.failure(code: "unsupported", message: "Unsupported agent pane request: \(Self.method)")
        }
        guard await handler(self) else {
            return AgentPaneReply.failure(code: "reroute_failed", message: "Could not open an agy terminal tab.")
        }
        return AgentPaneReply.success(["rerouted": true])
    }
}

/// Materializes pasted/in-memory images and files to disk and builds the `agy` terminal command.
public nonisolated struct AgyTerminalRerouteBuilder {
    public nonisolated init() {}
    public nonisolated struct PreparedCommand: Equatable, Sendable {
        public let shellCommand: String
        public let prompt: String
        public let attachmentPaths: [String]
        public let addedDirectories: [String]
        public let launcherScriptPath: String?

        public init(
            shellCommand: String,
            prompt: String,
            attachmentPaths: [String],
            addedDirectories: [String],
            launcherScriptPath: String? = nil
        ) {
            self.shellCommand = shellCommand
            self.prompt = prompt
            self.attachmentPaths = attachmentPaths
            self.addedDirectories = addedDirectories
            self.launcherScriptPath = launcherScriptPath
        }
    }

    public static var defaultStagingRoot: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("cmux-agy-attachments", isDirectory: true)
    }

    private static let launcherScriptName = "run.sh"

    /// Prepares the exact shell command for `request`, writing any base64/text-only attachments
    /// to readable files under `stagingRoot` so `agy` can inspect every attached image and file.
    public static func prepare(
        _ request: AgentPaneAgyTerminalRerouteRequest,
        cwd: String?,
        model: String = AgentPaneAgyTerminalRerouteRequest.defaultModel,
        stagingRoot: URL = defaultStagingRoot,
        fileManager: FileManager = .default
    ) throws -> PreparedCommand {
        let stagingFolder = stagingRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        var createdStaging = false
        let ensureStaging: () throws -> URL = {
            if !createdStaging {
                try fileManager.createDirectory(at: stagingFolder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
                createdStaging = true
            }
            return stagingFolder
        }
        var paths: [String] = []
        var seenPaths = Set<String>()
        // Reserve launcher script filename upfront so no user attachment can collide with it.
        var usedNames: Set<String> = [launcherScriptName]
        for attachment in request.attachments {
            if let resolved = resolveExistingPath(attachment.path, fileManager: fileManager) {
                if seenPaths.insert(resolved).inserted { paths.append(resolved) }
                continue
            }
            if let encoded = attachment.dataBase64,
               let bytes = Data(base64Encoded: encoded, options: [.ignoreUnknownCharacters]), !bytes.isEmpty {
                let folder = try ensureStaging()
                let fileName = uniqueFileName(for: attachment.name, mimeType: attachment.mimeType, fallbackExt: "bin", used: &usedNames)
                let destination = folder.appendingPathComponent(fileName, isDirectory: false)
                try writePrivateFile(bytes, to: destination, permissions: 0o600, fileManager: fileManager)
                if seenPaths.insert(destination.path).inserted { paths.append(destination.path) }
                continue
            }
            if let text = attachment.text, !text.isEmpty {
                let folder = try ensureStaging()
                let fileName = uniqueFileName(for: attachment.name, mimeType: attachment.mimeType, fallbackExt: "txt", used: &usedNames)
                let destination = folder.appendingPathComponent(fileName, isDirectory: false)
                try writePrivateFile(Data(text.utf8), to: destination, permissions: 0o600, fileManager: fileManager)
                if seenPaths.insert(destination.path).inserted { paths.append(destination.path) }
            }
        }
        return try buildCommand(text: request.text, attachmentPaths: paths, cwd: cwd ?? request.cwd,
                                model: model, fileManager: fileManager, ensureStaging: ensureStaging)
    }

    static func buildCommand(
        text: String,
        attachmentPaths: [String],
        cwd: String?,
        model: String = AgentPaneAgyTerminalRerouteRequest.defaultModel,
        fileManager: FileManager = .default,
        ensureStaging: () throws -> URL
    ) throws -> PreparedCommand {
        let cleanedText = text.replacingOccurrences(of: "\0", with: "")
        let cleanedModel = model.replacingOccurrences(of: "\0", with: "")
        let trimmed = cleanedText.trimmingCharacters(in: .whitespacesAndNewlines)
        let prompt: String
        if attachmentPaths.isEmpty {
            prompt = trimmed
        } else {
            let list = attachmentPaths.map { "- \($0)" }.joined(separator: "\n")
            let note = "Attached files (read these files directly):\n\(list)"
            prompt = trimmed.isEmpty ? note : "\(trimmed)\n\n\(note)"
        }
        guard !prompt.isEmpty else { throw AgyTerminalRerouteError.emptyPrompt }

        let addedDirs = directoriesOutsideWorkspace(attachmentPaths, cwd: cwd, fileManager: fileManager)
        var parts = ["agy", "--model", posixSingleQuote(cleanedModel), "--dangerously-skip-permissions"]
        for dir in addedDirs {
            parts.append("--add-dir")
            parts.append(posixSingleQuote(dir))
        }
        parts.append("-i")
        parts.append(posixSingleQuote(prompt))
        let directCommand = parts.joined(separator: " ")

        let needsLauncherScript =
            directCommand.utf8.count > AgentPaneAgyTerminalRerouteRequest.maximumInlineTypedLineBytes ||
            containsUnsafePTYCharacters(directCommand) ||
            cleanedModel.contains("'") ||
            prompt.contains("'") || prompt.contains("\\") ||
            addedDirs.contains(where: { $0.contains("'") || $0.contains("\\") })

        if !needsLauncherScript {
            return PreparedCommand(shellCommand: directCommand, prompt: prompt,
                                   attachmentPaths: attachmentPaths, addedDirectories: addedDirs)
        }

        // Write a self-deleting 0700 /bin/sh launcher script so the typed PTY line is always short
        // (< 150 bytes, safe under macOS MAX_CANON 1024), works identically in zsh/bash/fish, and
        // can never inject PTY control characters (Ctrl-C/Ctrl-U/ESC/newlines) into the shell.
        let folder = try ensureStaging()
        let scriptURL = folder.appendingPathComponent(launcherScriptName, isDirectory: false)
        guard !scriptURL.path.contains("'"), !containsUnsafePTYCharacters(scriptURL.path) else {
            throw AgyTerminalRerouteError.unsafeStagingPath
        }
        let body = "#!/bin/sh\nrm -f \"$0\"\nexec \(directCommand)\n"
        try writePrivateFile(Data(body.utf8), to: scriptURL, permissions: 0o700, fileManager: fileManager)
        return PreparedCommand(shellCommand: "/bin/sh '\(scriptURL.path)'", prompt: prompt,
                               attachmentPaths: attachmentPaths, addedDirectories: addedDirs,
                               launcherScriptPath: scriptURL.path)
    }

    public static func posixSingleQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    public static func containsUnsafePTYCharacters(_ value: String) -> Bool {
        value.unicodeScalars.contains { scalar in
            scalar.value < 0x20 || scalar.value == 0x7F || (scalar.value >= 0x80 && scalar.value <= 0x9F)
        }
    }

    private static func writePrivateFile(_ data: Data, to url: URL, permissions: Int, fileManager: FileManager) throws {
        guard fileManager.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: permissions]) else {
            throw AgyTerminalRerouteError.writeFailed(url.path)
        }
    }

    private static func resolveExistingPath(_ raw: String?, fileManager: FileManager) -> String? {
        guard let raw, !raw.isEmpty, !raw.contains("\0") else { return nil }
        let expanded = raw == "~" || raw.hasPrefix("~/") ? NSHomeDirectory() + raw.dropFirst() : raw
        guard expanded.hasPrefix("/") else { return nil }
        let standardized = URL(fileURLWithPath: expanded).standardizedFileURL.path
        return fileManager.fileExists(atPath: standardized) ? standardized : nil
    }

    private static func directoriesOutsideWorkspace(_ paths: [String], cwd: String?, fileManager: FileManager) -> [String] {
        let normalizedCwd = cwd.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
        let cwdPrefix = normalizedCwd.map { $0.hasSuffix("/") ? $0 : $0 + "/" }
        var dirs: [String] = []
        var seen = Set<String>()
        for path in paths {
            var isDirectory: ObjCBool = false
            let exists = fileManager.fileExists(atPath: path, isDirectory: &isDirectory)
            let url = URL(fileURLWithPath: path).standardizedFileURL
            let dir = (exists && isDirectory.boolValue ? url : url.deletingLastPathComponent()).standardizedFileURL.path
            if let normalizedCwd, let cwdPrefix, dir == normalizedCwd || dir.hasPrefix(cwdPrefix) { continue }
            if seen.insert(dir).inserted { dirs.append(dir) }
        }
        return dirs
    }

    private static func uniqueFileName(for rawName: String, mimeType: String, fallbackExt: String, used: inout Set<String>) -> String {
        let last = URL(fileURLWithPath: rawName).lastPathComponent
        let sanitized = last.replacingOccurrences(of: #"[^A-Za-z0-9._-]"#, with: "_", options: .regularExpression)
        let strippedLeadingDots = String(sanitized.drop(while: { $0 == "." }))
        let base = strippedLeadingDots.isEmpty ? "attachment" : strippedLeadingDots
        let url = URL(fileURLWithPath: base)
        let ext = !url.pathExtension.isEmpty ? url.pathExtension.lowercased() : extensionForMimeType(mimeType) ?? fallbackExt
        let rawStem = url.pathExtension.isEmpty ? base : url.deletingPathExtension().lastPathComponent
        let stem = rawStem.isEmpty ? "attachment" : rawStem
        var candidate = "\(stem).\(ext)"
        var index = 2
        while !used.insert(candidate.lowercased()).inserted {
            candidate = "\(stem)-\(index).\(ext)"
            index += 1
        }
        return candidate
    }

    private static func extensionForMimeType(_ mimeType: String) -> String? {
        switch mimeType.lowercased() {
        case "image/png": "png"
        case "image/jpeg", "image/jpg": "jpg"
        case "image/gif": "gif"
        case "image/webp": "webp"
        case "image/svg+xml": "svg"
        case "image/tiff": "tiff"
        case "image/bmp": "bmp"
        case "application/pdf": "pdf"
        case "audio/mpeg": "mp3"
        case "audio/wav", "audio/x-wav": "wav"
        case "audio/mp4", "audio/m4a": "m4a"
        case "text/plain": "txt"
        case "text/markdown": "md"
        case "application/json": "json"
        default: nil
        }
    }
}
