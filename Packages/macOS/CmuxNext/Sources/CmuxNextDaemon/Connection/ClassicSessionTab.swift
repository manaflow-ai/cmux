public import Foundation

/// The file a classic markdown or file preview tab showed.
public struct ClassicSessionFile: Decodable, Sendable, Equatable {
    /// Its absolute path on this Mac.
    public var path: String
    /// A markdown viewer; else a file preview.
    public var markdown: Bool

    /// The `file://` URL of ``path``.
    public var url: URL { URL(fileURLWithPath: path) }
}

/// A terminal, browser, markdown or file preview tab.
public struct ClassicSessionTab: Decodable, Sendable, Equatable {
    public var workingDirectory: String?
    public var title: String?
    /// A browser tab's page; nil for a terminal.
    public var url: String?
    public var agent: ClassicSessionAgent?
    /// What the terminal prints once above its first prompt: classic's scrollback, already
    /// cut to classic's limits and stripped to text and color by the daemon.
    public var scrollback: String?
    /// A markdown or file preview tab's file; nil for a terminal or page (and from an older daemon).
    public var file: ClassicSessionFile?
    /// Pinned in its pane.
    public var pinned: Bool

    enum CodingKeys: String, CodingKey { case workingDirectory = "working_directory", title, url, agent, scrollback, file, pinned }

    public init(workingDirectory: String? = nil, title: String? = nil, url: String? = nil, agent: ClassicSessionAgent? = nil,
                scrollback: String? = nil, file: ClassicSessionFile? = nil, pinned: Bool = false) {
        self.workingDirectory = workingDirectory
        self.title = title
        self.url = url
        self.agent = agent
        self.scrollback = scrollback
        self.file = file
        self.pinned = pinned
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        workingDirectory = try container.decodeIfPresent(String.self, forKey: .workingDirectory)
        title = try container.decodeIfPresent(String.self, forKey: .title)
        url = try container.decodeIfPresent(String.self, forKey: .url)
        agent = try container.decodeIfPresent(ClassicSessionAgent.self, forKey: .agent)
        scrollback = try container.decodeIfPresent(String.self, forKey: .scrollback)
        file = try container.decodeIfPresent(ClassicSessionFile.self, forKey: .file)
        pinned = try container.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
    }
}

/// A pane and its tabs.
public struct ClassicSessionPane: Decodable, Sendable, Equatable {
    public var tabs: [ClassicSessionTab]
    public var selectedTab: Int
    /// The pane classic focused in its workspace.
    public var focused: Bool

    enum CodingKeys: String, CodingKey { case tabs, selectedTab = "selected_tab", focused }

    public init(tabs: [ClassicSessionTab], selectedTab: Int, focused: Bool = false) {
        self.tabs = tabs
        self.selectedTab = selectedTab
        self.focused = focused
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        tabs = try container.decode([ClassicSessionTab].self, forKey: .tabs)
        selectedTab = try container.decode(Int.self, forKey: .selectedTab)
        focused = try container.decodeIfPresent(Bool.self, forKey: .focused) ?? false
    }
}
