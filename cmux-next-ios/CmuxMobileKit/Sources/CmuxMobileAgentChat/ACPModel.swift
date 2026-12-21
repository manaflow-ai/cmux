import CmuxMobileModel
import Foundation

// ACP data as acpmux relays it (cmux-tui/crates/acpmux/docs/acpmux-schema.json,
// agent `session/update` notifications and acpmux mux records). Field names in
// `CodingKeys` match the wire exactly so the link-backed source can decode frames
// straight into these types.

/// Any JSON value (rawInput, rawOutput, _meta).
public enum JSONValue: Hashable, Sendable, Codable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Double.self) { self = .number(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode([JSONValue].self) { self = .array(value) }
        else { self = .object(try container.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    public subscript(key: String) -> JSONValue? {
        if case .object(let object) = self { return object[key] }
        return nil
    }

    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    public var numberValue: Double? {
        if case .number(let value) = self { return value }
        return nil
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }
}

/// ACP ContentBlock (subset the transcript renders).
public enum ACPContentBlock: Hashable, Sendable, Codable {
    case text(String)
    case image(mimeType: String, data: String)
    case resourceLink(uri: String, name: String)

    private enum CodingKeys: String, CodingKey { case type, text, mimeType, data, uri, name }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(String.self, forKey: .type) {
        case "image":
            // A block without its bytes (a `uri` only) is no image a client draws: it decodes
            // empty and is left out, never dropping the update that holds it.
            self = .image(mimeType: try container.decodeIfPresent(String.self, forKey: .mimeType) ?? "",
                          data: try container.decodeIfPresent(String.self, forKey: .data) ?? "")
        case "resource_link":
            self = .resourceLink(uri: try container.decode(String.self, forKey: .uri), name: try container.decodeIfPresent(String.self, forKey: .name) ?? "")
        default:
            self = .text(try container.decodeIfPresent(String.self, forKey: .text) ?? "")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .text(let text):
            try container.encode("text", forKey: .type)
            try container.encode(text, forKey: .text)
        case .image(let mimeType, let data):
            try container.encode("image", forKey: .type)
            try container.encode(mimeType, forKey: .mimeType)
            try container.encode(data, forKey: .data)
        case .resourceLink(let uri, let name):
            try container.encode("resource_link", forKey: .type)
            try container.encode(uri, forKey: .uri)
            try container.encode(name, forKey: .name)
        }
    }

    public var text: String? {
        if case .text(let text) = self { return text }
        return nil
    }
}

public struct ACPToolCall: Hashable, Sendable, Codable, Identifiable {
    public enum Kind: String, Hashable, Sendable, Codable {
        case read, edit, delete, move, search, execute, think, fetch, other
        case switchMode = "switch_mode"
        case fileChange

        public init(from decoder: any Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Kind(rawValue: raw) ?? .other
        }
    }

    public enum Status: String, Hashable, Sendable, Codable {
        case pending
        case inProgress = "in_progress"
        case completed
        case failed
    }

    public enum Content: Hashable, Sendable, Codable {
        case content(ACPContentBlock)
        case diff(path: String, oldText: String?, newText: String)
        case terminal(terminalId: String)

        private enum CodingKeys: String, CodingKey { case type, content, path, oldText, newText, terminalId }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            switch try container.decode(String.self, forKey: .type) {
            case "diff":
                self = .diff(
                    path: try container.decode(String.self, forKey: .path),
                    oldText: try container.decodeIfPresent(String.self, forKey: .oldText),
                    newText: try container.decode(String.self, forKey: .newText)
                )
            case "terminal":
                self = .terminal(terminalId: try container.decode(String.self, forKey: .terminalId))
            case "content":
                self = .content(try container.decode(ACPContentBlock.self, forKey: .content))
            default:
                // A bare block (`{type: "image", ...}` without its `content` wrapper), as the
                // Mac reads one too (direct/toolItems.ts `imagesFromContent`).
                self = .content(try ACPContentBlock(from: decoder))
            }
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .content(let block):
                try container.encode("content", forKey: .type)
                try container.encode(block, forKey: .content)
            case .diff(let path, let oldText, let newText):
                try container.encode("diff", forKey: .type)
                try container.encode(path, forKey: .path)
                try container.encodeIfPresent(oldText, forKey: .oldText)
                try container.encode(newText, forKey: .newText)
            case .terminal(let terminalId):
                try container.encode("terminal", forKey: .type)
                try container.encode(terminalId, forKey: .terminalId)
            }
        }
    }

    public struct Location: Hashable, Sendable, Codable {
        public var path: String
        public var line: Int?

        public init(path: String, line: Int? = nil) {
            self.path = path
            self.line = line
        }
    }

    public var id: String
    public var title: String
    public var kind: Kind
    public var status: Status
    public var content: [Content]
    public var locations: [Location]
    public var rawInput: JSONValue?
    public var rawOutput: JSONValue?
    /// The Mac sent this call's output cut short (a page's oversized tool output); the whole
    /// record loads when the person opens it (``AgentChatStore/loadFullOutput(of:)``). Nil: whole.
    public var outputCut: ACPToolOutputCut?
    /// What a terminal-drawn shell call printed so far: pi (pi-acp) streams a bash call's output only
    /// as `_meta.terminal_output.data`, each update the part printed since the last (the Mac's
    /// direct/toolItems.ts `terminalOutput`). Nil for any other call.
    public var terminalOutput: String?
    /// Client-side timing (first event, first terminal status).
    public var startedAt: Date?
    public var endedAt: Date?

    private enum CodingKeys: String, CodingKey {
        case id = "toolCallId", title, kind, status, content, locations, rawInput, rawOutput
        /// Client-side only (never on the wire): kept when a transcript spills to disk (`RowSpill`).
        case startedAt, endedAt, outputCut, terminalOutput
    }

    public init(
        id: String, title: String, kind: Kind, status: Status = .inProgress, content: [Content] = [],
        locations: [Location] = [], rawInput: JSONValue? = nil, rawOutput: JSONValue? = nil
    ) {
        self.id = id
        self.title = title
        self.kind = kind
        self.status = status
        self.content = content
        self.locations = locations
        self.rawInput = rawInput
        self.rawOutput = rawOutput
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
        kind = try container.decodeIfPresent(Kind.self, forKey: .kind) ?? .other
        status = try container.decodeIfPresent(Status.self, forKey: .status) ?? .inProgress
        content = try container.decodeIfPresent([Content].self, forKey: .content) ?? []
        locations = try container.decodeIfPresent([Location].self, forKey: .locations) ?? []
        rawInput = try container.decodeIfPresent(JSONValue.self, forKey: .rawInput)
        rawOutput = try container.decodeIfPresent(JSONValue.self, forKey: .rawOutput)
        startedAt = try container.decodeIfPresent(Date.self, forKey: .startedAt)
        endedAt = try container.decodeIfPresent(Date.self, forKey: .endedAt)
        outputCut = try container.decodeIfPresent(ACPToolOutputCut.self, forKey: .outputCut) ?? ACPToolOutputCut.marked(in: decoder)
        terminalOutput = try container.decodeIfPresent(String.self, forKey: .terminalOutput) ?? ACPTerminalOutput.printed(in: decoder)
    }

    /// Applies a `tool_call_update`: only present fields change; `content` replaces.
    public mutating func apply(_ update: ACPToolCallUpdate) {
        if let title = update.title { self.title = title }
        if let kind = update.kind { self.kind = kind }
        if let status = update.status { self.status = status }
        if let content = update.content { self.content = content }
        if let locations = update.locations { self.locations = locations }
        if let rawInput = update.rawInput { self.rawInput = rawInput }
        if let rawOutput = update.rawOutput { self.rawOutput = rawOutput }
        // A terminal's output comes in parts: each adds to what the call printed so far.
        if let printed = update.terminalOutput { terminalOutput = (terminalOutput ?? "") + printed }
        // A cut update's marker is the call's; content that replaces the shown output whole
        // ends it. A rawOutput-only update leaves a cut content marked.
        if let cut = update.outputCut {
            outputCut = cut
        } else if update.content != nil {
            outputCut = nil
        }
    }

    /// The shell command for execute calls: `rawInput.command` as a string or argv (`sh -lc script` shows the script).
    public var command: String? {
        guard let command = rawInput?["command"] else { return nil }
        if let string = command.stringValue { return string }
        if let argv = command.arrayValue?.compactMap(\.stringValue) {
            if argv.count == 3, ["sh", "bash", "zsh"].contains(argv[0]), argv[1].hasPrefix("-") { return argv[2] }
            return argv.joined(separator: " ")
        }
        return nil
    }

    public var exitCode: Int? {
        (rawOutput?["exit_code"] ?? rawOutput?["exitCode"])?.numberValue.map { Int($0) }
    }

    public var isFailed: Bool { status == .failed || (exitCode ?? 0) != 0 }
    public var isRunning: Bool { status == .pending || status == .inProgress }

    public var diffs: [(path: String, oldText: String?, newText: String)] {
        content.compactMap {
            if case .diff(let path, let oldText, let newText) = $0 { return (path, oldText, newText) }
            return nil
        }
    }

    /// The call's output as the Mac shows it (direct/toolItems.ts `mergeToolItem`): its content's
    /// text; else Codex's `rawOutput.formatted_output` (a call that failed before it printed, its
    /// content empty); else what a terminal-drawn call printed (pi's `_meta.terminal_output`).
    public var outputText: String {
        let text = content.compactMap {
            if case .content(let block) = $0 { return block.text }
            return nil
        }.joined(separator: "\n")
        if !text.isEmpty { return text }
        if let formatted = rawOutput?["formatted_output"]?.stringValue, !formatted.isEmpty { return formatted }
        return terminalOutput ?? ""
    }

    /// Whether the call returned an image it shows (``images`` is not empty), without collecting them.
    public var hasImages: Bool {
        content.contains {
            if case .content(.image(let mimeType, let data)) = $0 { ACPToolImage.shows(mimeType: mimeType, base64: data) } else { false }
        }
    }

    /// The images the call returned (ACP `image` blocks in its content, bare or wrapped), as the
    /// Mac keeps them (direct/toolItems.ts `imagesFromContent`, toolImages.ts): a PNG, JPEG, GIF or
    /// WebP whose base64 is at most 8 MiB, each once, at most four.
    public var images: [ACPToolImage] {
        var found: [ACPToolImage] = []
        for item in content {
            guard found.count < ACPToolImage.maxPerCall, case .content(.image(let mimeType, let data)) = item,
                  ACPToolImage.shows(mimeType: mimeType, base64: data),
                  !found.contains(where: { $0.base64.utf8.count == data.utf8.count && $0.base64 == data }) else { continue }
            found.append(ACPToolImage(index: found.count, mimeType: mimeType, base64: data))
        }
        return found
    }
}

/// An image a tool call returned (``ACPToolCall/images``): its type and its base64 bytes, decoded
/// only off the main thread (`ToolImageStrip`).
public struct ACPToolImage: Hashable, Sendable, Identifiable {
    /// The types the Mac draws (direct/toolItems.ts `imagesFromContent`).
    public static let mimeTypes: Set<String> = ["image/png", "image/jpeg", "image/gif", "image/webp"]
    /// The largest image kept, by its base64 text (the Mac's `MAX_TOOL_IMAGE_LENGTH`).
    public static let maxBase64Length = 8 * 1024 * 1024
    /// The most images one call shows (the Mac's `MAX_TOOL_IMAGES`).
    public static let maxPerCall = 4

    /// Whether a block of this type and size is shown.
    static func shows(mimeType: String, base64: String) -> Bool {
        mimeTypes.contains(mimeType) && !base64.isEmpty && base64.utf8.count <= maxBase64Length
    }

    /// Its place among the call's images.
    public var index: Int
    public var mimeType: String
    public var base64: String

    /// Its place, size and a sample of its middle: cheap to hash (a base64 PNG's head and tail are
    /// the same for every image), and new when an update replaces the image.
    public var id: String {
        let bytes = base64.utf8
        let middle = bytes.index(bytes.startIndex, offsetBy: bytes.count / 2)
        // Base64's `/` and `+` would read as a path in a preview's file reference.
        let sample = bytes[middle...].prefix(24).map { byte -> Character in
            switch byte {
            case UInt8(ascii: "/"): "_"
            case UInt8(ascii: "+"): "-"
            default: Character(UnicodeScalar(byte))
            }
        }
        return "\(index)-\(bytes.count)-\(String(sample))"
    }

    /// The file name a preview shows: `image-1.png`.
    public var fileName: String {
        let ext = switch mimeType {
        case "image/jpeg": "jpg"
        case "image/gif": "gif"
        case "image/webp": "webp"
        default: "png"
        }
        return "image-\(index + 1).\(ext)"
    }
}

/// pi's terminal output part on a tool call record (`_meta.terminal_output.data`, the
/// terminal-in-a-tool-call `_meta` extension; cmux-tui acpmux hub/tool_shell.rs).
enum ACPTerminalOutput {
    private enum MetaKeys: String, CodingKey { case meta = "_meta" }
    private struct Meta: Decodable {
        struct Output: Decodable { var data: String? }
        var terminalOutput: Output?
        private enum CodingKeys: String, CodingKey { case terminalOutput = "terminal_output" }
    }

    /// The part the record printed, if any; a malformed `_meta` reads as none.
    static func printed(in decoder: any Decoder) -> String? {
        guard let container = try? decoder.container(keyedBy: MetaKeys.self),
              let meta = try? container.decodeIfPresent(Meta.self, forKey: .meta),
              let data = meta.terminalOutput?.data, !data.isEmpty else { return nil }
        return data
    }
}

/// `tool_call_update`: every field optional.
public struct ACPToolCallUpdate: Hashable, Sendable, Codable {
    public var toolCallId: String
    public var title: String?
    public var kind: ACPToolCall.Kind?
    public var status: ACPToolCall.Status?
    public var content: [ACPToolCall.Content]?
    public var locations: [ACPToolCall.Location]?
    public var rawInput: JSONValue?
    public var rawOutput: JSONValue?
    /// The Mac cut this update's output (`_meta.acpmux.cut`); nil: it is whole.
    public var outputCut: ACPToolOutputCut?
    /// What a terminal-drawn call printed since its last update (pi's `_meta.terminal_output.data`).
    public var terminalOutput: String?

    public init(
        toolCallId: String, title: String? = nil, kind: ACPToolCall.Kind? = nil, status: ACPToolCall.Status? = nil,
        content: [ACPToolCall.Content]? = nil, locations: [ACPToolCall.Location]? = nil, rawInput: JSONValue? = nil, rawOutput: JSONValue? = nil,
        outputCut: ACPToolOutputCut? = nil, terminalOutput: String? = nil
    ) {
        self.toolCallId = toolCallId
        self.title = title
        self.kind = kind
        self.status = status
        self.content = content
        self.locations = locations
        self.rawInput = rawInput
        self.rawOutput = rawOutput
        self.outputCut = outputCut
        self.terminalOutput = terminalOutput
    }

    private enum CodingKeys: String, CodingKey {
        case toolCallId, title, kind, status, content, locations, rawInput, rawOutput, outputCut, terminalOutput
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        toolCallId = try container.decode(String.self, forKey: .toolCallId)
        title = try container.decodeIfPresent(String.self, forKey: .title)
        kind = try container.decodeIfPresent(ACPToolCall.Kind.self, forKey: .kind)
        status = try container.decodeIfPresent(ACPToolCall.Status.self, forKey: .status)
        content = try container.decodeIfPresent([ACPToolCall.Content].self, forKey: .content)
        locations = try container.decodeIfPresent([ACPToolCall.Location].self, forKey: .locations)
        rawInput = try container.decodeIfPresent(JSONValue.self, forKey: .rawInput)
        rawOutput = try container.decodeIfPresent(JSONValue.self, forKey: .rawOutput)
        outputCut = try container.decodeIfPresent(ACPToolOutputCut.self, forKey: .outputCut) ?? ACPToolOutputCut.marked(in: decoder)
        terminalOutput = try container.decodeIfPresent(String.self, forKey: .terminalOutput) ?? ACPTerminalOutput.printed(in: decoder)
    }
}

/// A tool call's output the Mac sent cut to its head (`_acpmux/events` `toolOutputMaxBytes`,
/// cmux-tui acpmux `hub/tool_output_cut.rs`): the whole record's size, and its seq, which reads it
/// whole.
public struct ACPToolOutputCut: Hashable, Sendable, Codable {
    /// The whole record's bytes on the Mac.
    public var bytes: Int
    /// The record's seq in the chat's log.
    public var seq: Int

    public init(bytes: Int, seq: Int) {
        self.bytes = bytes
        self.seq = seq
    }

    private enum MetaKeys: String, CodingKey { case meta = "_meta" }
    private struct Meta: Decodable {
        struct Acpmux: Decodable { var cut: ACPToolOutputCut? }
        var acpmux: Acpmux?
    }

    /// The marker in an update's `_meta.acpmux.cut`, if any; a malformed `_meta` reads as none.
    static func marked(in decoder: any Decoder) -> ACPToolOutputCut? {
        guard let container = try? decoder.container(keyedBy: MetaKeys.self),
              let meta = try? container.decodeIfPresent(Meta.self, forKey: .meta) else { return nil }
        return meta.acpmux?.cut
    }
}

public struct ACPPermissionOption: Hashable, Sendable, Codable, Identifiable {
    public enum Kind: String, Hashable, Sendable, Codable {
        case allowOnce = "allow_once"
        case allowAlways = "allow_always"
        case rejectOnce = "reject_once"
        case rejectAlways = "reject_always"
    }

    public var id: String
    public var name: String
    public var kind: Kind

    private enum CodingKeys: String, CodingKey { case id = "optionId", name, kind }

    public init(id: String, name: String, kind: Kind) {
        self.id = id
        self.name = name
        self.kind = kind
    }

    public var isAllow: Bool { kind == .allowOnce || kind == .allowAlways }

    /// The button's words, as the Mac's agent pane says them ("Allow once", "Deny"); an
    /// option with its own words ("Answer", "Allow and run it") keeps them.
    public var phoneLabel: String {
        switch (kind, name.lowercased()) {
        case (.allowOnce, "allow"), (.allowOnce, "allow once"), (.allowOnce, ""): "Allow once"
        case (.rejectOnce, "reject"), (.rejectOnce, "deny"), (.rejectOnce, "reject once"), (.rejectOnce, ""): "Deny"
        default: name
        }
    }
}

/// acpmux's marker on the ask it raises when macOS refused an agent's file read on the Mac
/// (cmux-tui acpmux `hub/permissions/external.rs`): `toolCall._meta.acpmux.externalAccess`
/// `{kind, target, operation, platform}`. Decoded as strictly as the Mac's agent pane does
/// (webviews `permissions/externalAccess.ts`): any other shape is no marker, so arbitrary tool
/// text never turns an ask into an access card. acpmux strips a marker it didn't raise itself.
public struct ACPExternalAccess: Hashable, Sendable, Codable {
    public enum Kind: String, Hashable, Sendable, Codable {
        /// The folder's own switch in Files & Folders (Desktop, Documents, ...).
        case filesAndFolders = "files_and_folders"
        /// Full Disk Access (other apps' data).
        case fullDiskAccess = "full_disk_access"
    }

    public var kind: Kind
    /// The absolute path the agent tried to read.
    public var target: String
    /// `read_text_file`, the only operation acpmux raises this for.
    public var operation: String
    /// `macos`.
    public var platform: String

    public init(kind: Kind, target: String, operation: String = "read_text_file", platform: String = "macos") {
        self.kind = kind
        self.target = target
        self.operation = operation
        self.platform = platform
    }

    /// The marker of a `session/request_permission` tool call, or nil.
    public init?(toolCall: JSONValue) {
        guard let value = toolCall["_meta"]?["acpmux"]?["externalAccess"],
              let kind = value["kind"]?.stringValue.flatMap(Kind.init(rawValue:)),
              let target = value["target"]?.stringValue, target.hasPrefix("/"),
              value["operation"]?.stringValue == "read_text_file",
              value["platform"]?.stringValue == "macos" else { return nil }
        self.init(kind: kind, target: target)
    }

    /// The privacy setting that opens it, with the folder named from the path when it is one
    /// macOS asks about by name.
    public var access: MacPrivacyAccess {
        switch kind {
        case .filesAndFolders: .filesAndFolders(kind: MacPrivacyAccess.folderKind(ofPath: target))
        case .fullDiskAccess: .fullDisk
        }
    }

    /// "cmux needs access to <path>", as the Mac's agent pane titles the card.
    public var title: String { MacPrivacyAccess.externalTitle(target: target) }

    /// What to allow on which Mac ("your Mac" when its name is unknown), where that is, and what
    /// Allow once does: one line each.
    public func explanation(macName: String?) -> [String] {
        let mac = macName.flatMap { $0.isEmpty ? nil : $0 } ?? MacPrivacyAccess.yourMac
        return [access.title(macName: mac), access.settingsPath, MacPrivacyAccess.externalRetry]
    }
}

/// `session/request_permission` as acpmux relays it (`_acpmux/permission_pending`).
public struct ACPPermissionRequest: Hashable, Sendable, Codable, Identifiable {
    public var id: String
    public var toolCall: ACPToolCall
    public var options: [ACPPermissionOption]
    public var cwd: String?
    /// The plan a plan approval asks about, as Markdown (Claude Code's ExitPlanMode, Grok's and
    /// Cursor's plan modes; `plan(toolCall:)`). Nil for any other ask.
    public var plan: String?
    /// The phone's own question before a chat starts ("Start in your home folder?"): the card's
    /// headline in place of "<agent> wants to …", with the tool call's title as its plain body.
    /// Nil for every ask from an agent.
    public var heading: String?
    /// A read macOS blocked on the Mac, raised by acpmux itself (`_meta.acpmux.externalAccess`,
    /// `ACPExternalAccess`): the card says which privacy setting on which Mac opens it. Nil for any
    /// other ask.
    public var externalAccess: ACPExternalAccess?

    public init(id: String, toolCall: ACPToolCall, options: [ACPPermissionOption], cwd: String? = nil, plan: String? = nil,
                heading: String? = nil, externalAccess: ACPExternalAccess? = nil) {
        self.id = id
        self.toolCall = toolCall
        self.options = options
        self.cwd = cwd
        self.plan = plan
        self.heading = heading
        self.externalAccess = externalAccess
    }

    /// The plan of a `session/request_permission` tool call, as the Mac pane reads it (webviews
    /// direct.ts `permissionPlan`): one acpmux attached (`_meta.acpmux.plan.markdown`), Claude
    /// Code's ExitPlanMode input `plan`, or the plan of the
    /// `switch_mode` ask acpmux builds from Grok's and Cursor's plan approvals, from its input or
    /// else its text content. Nil for any other ask and for a plan approval with no plan text.
    public static func plan(toolCall: JSONValue) -> String? {
        if let attached = toolCall["_meta"]?["acpmux"]?["plan"]?["markdown"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
           !attached.isEmpty {
            return attached
        }
        let exitPlanMode = toolCall["_meta"]?["claude"]?["tool"]?.stringValue == "ExitPlanMode"
        guard exitPlanMode || toolCall["kind"]?.stringValue == "switch_mode" else { return nil }
        if let input = toolCall["rawInput"]?["plan"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
           !input.isEmpty {
            return input
        }
        let text = (toolCall["content"]?.arrayValue ?? [])
            .compactMap { item -> String? in
                guard item["type"]?.stringValue == "content", item["content"]?["type"]?.stringValue == "text" else { return nil }
                return item["content"]?["text"]?.stringValue
            }
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: "\n\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// An option's button words: a plan approval's Approve plan and Keep planning, as the Mac
    /// pane's plan card says them; any other ask's `phoneLabel`.
    public func label(for option: ACPPermissionOption) -> String {
        guard plan != nil else { return option.phoneLabel }
        switch option.kind {
        case .allowOnce: return "Approve plan"
        case .rejectOnce: return "Keep planning"
        default: return option.phoneLabel
        }
    }
}

public struct ACPAvailableCommand: Hashable, Sendable, Codable, Identifiable {
    public var id: String { name }
    public var name: String
    public var description: String
    public var hint: String?

    public init(name: String, description: String, hint: String? = nil) {
        self.name = name
        self.description = description
        self.hint = hint
    }
}

/// `configOptions` entry (`session/set_config_option`).
public struct ACPConfigOption: Hashable, Sendable, Codable, Identifiable {
    public struct Value: Hashable, Sendable, Codable {
        public var value: String
        public var name: String?
        public var description: String?

        public init(value: String, name: String? = nil, description: String? = nil) {
            self.value = value
            self.name = name
            self.description = description
        }
    }

    public var id: String
    public var name: String?
    public var category: String?
    public var currentValue: String?
    public var options: [Value]

    public init(id: String, name: String? = nil, category: String? = nil, currentValue: String? = nil, options: [Value]) {
        self.id = id
        self.name = name
        self.category = category
        self.currentValue = currentValue
        self.options = options
    }

    /// The effort picker reads `category == "thought_level"` or id `effort` / `reasoning_effort`.
    public var isEffort: Bool { category == "thought_level" || id == "effort" || id == "reasoning_effort" }
}

public struct ACPModelInfo: Hashable, Sendable, Codable, Identifiable {
    public var id: String
    public var name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

public struct ACPMode: Hashable, Sendable, Codable, Identifiable {
    public var id: String
    public var name: String
    public var description: String?

    public init(id: String, name: String, description: String? = nil) {
        self.id = id
        self.name = name
        self.description = description
    }
}

extension ACPMode {
    /// The markers of cmux-tui/spec/full-access-modes.json, the rule acpmux (`hub/start_mode.rs`)
    /// and the Mac (`AgentPaneModeConfirmation`) apply.
    static let fullAccessMarkers = ["bypass", "fullaccess", "yolo", "dangerous", "autoapprove", "skippermissions", "allowall"]

    /// A mode that skips every approval: lowercased, without `-`, `_` or spaces, it contains a marker.
    public static func isFullAccess(_ id: String) -> Bool {
        let folded = String(id.lowercased().filter { !"-_ ".contains($0) })
        return fullAccessMarkers.contains { folded.contains($0) }
    }

    /// The SF Symbol the composer's model pill shows for a mode other than the agent's first, in
    /// place of its name ("Opus 5.5 Bypass permissions Medium" read as three equal words, issue
    /// 51331): full access a shield, plan a checklist, edits accepted a pencil, any other mode a
    /// generic slider. The name stays in the pill's accessibility value and the Mode menu.
    public static func pillSymbol(_ id: String) -> String {
        if isFullAccess(id) { return "exclamationmark.shield" }
        let folded = String(id.lowercased().filter { !"-_ ".contains($0) })
        if folded.contains("plan") { return "list.bullet.clipboard" }
        if folded.contains("acceptedits") || folded.contains("autoedit") { return "pencil" }
        return "slider.horizontal.3"
    }
}

/// Agent `session/update` notifications (discriminator `sessionUpdate`).
public enum ACPSessionUpdate: Hashable, Sendable {
    case agentMessageChunk(text: String, messageId: String?)
    case agentThoughtChunk(text: String)
    case toolCall(ACPToolCall)
    case toolCallUpdate(ACPToolCallUpdate)
    case availableCommands([ACPAvailableCommand])
    case currentMode(String)
    case configOptions([ACPConfigOption])
    case usage(used: Int, size: Int)
    /// `session_info_update`: the agent named the session (ACP session title).
    case sessionInfo(title: String?)
}

extension ACPSessionUpdate: Decodable {
    private enum CodingKeys: String, CodingKey {
        case sessionUpdate, content, messageId, availableCommands, currentModeId, configOptions, used, size, toolCallId, title
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .sessionUpdate)
        switch kind {
        case "agent_message_chunk":
            let block = try container.decode(ACPContentBlock.self, forKey: .content)
            self = .agentMessageChunk(text: block.text ?? "", messageId: try container.decodeIfPresent(String.self, forKey: .messageId))
        case "agent_thought_chunk":
            self = .agentThoughtChunk(text: try container.decode(ACPContentBlock.self, forKey: .content).text ?? "")
        case "tool_call":
            self = .toolCall(try ACPToolCall(from: decoder))
        case "tool_call_update":
            self = .toolCallUpdate(try ACPToolCallUpdate(from: decoder))
        case "available_commands_update":
            let commands = try container.decode([ACPAvailableCommand].self, forKey: .availableCommands)
            self = .availableCommands(commands.map { var c = $0; if c.name.hasPrefix("/") { c.name.removeFirst() }; return c })
        case "current_mode_update":
            self = .currentMode(try container.decode(String.self, forKey: .currentModeId))
        case "config_option_update":
            self = .configOptions(try container.decode([ACPConfigOption].self, forKey: .configOptions))
        case "usage_update":
            self = .usage(used: try container.decode(Int.self, forKey: .used), size: try container.decode(Int.self, forKey: .size))
        case "session_info_update":
            self = .sessionInfo(title: try container.decodeIfPresent(String.self, forKey: .title))
        default:
            throw DecodingError.dataCorruptedError(forKey: .sessionUpdate, in: container, debugDescription: "Unhandled sessionUpdate \(kind)")
        }
    }
}
