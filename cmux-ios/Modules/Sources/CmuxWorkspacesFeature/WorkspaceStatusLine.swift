import CmuxDesignSystem
import CmuxDomain
import SwiftUI

/// What a workspace row's second line says.
enum WorkspaceLine: Equatable {
    /// An agent waits on the person: the phrase in the primary color, then what it works on.
    case needsYou(phrase: String, task: String?)
    /// An agent is at work: the whole line shimmers.
    case working(String)
    /// An agent finished: "Done" in the primary color, then the agent and its task.
    case done(String?)
    case plain(String)
    /// Nothing to say: the row is one line tall.
    case none

    /// - Parameters:
    ///   - isOffline: the workspace's Mac is offline, so its status is the last one known and the
    ///     line says where the workspace is instead.
    ///   - showsMac: the rows around it are of several Macs, so a quiet row names its own.
    init(_ workspace: Workspace, isOffline: Bool, showsMac: Bool) {
        if workspace.isCreating, !isOffline {
            self = .plain(Self.folderName(workspace.directory) ?? "Creating…")
            return
        }
        switch isOffline ? .idle : workspace.status {
        case .needsYou(let agent, let ask):
            self = .needsYou(phrase: Self.waitingPhrase(agent: agent, waiting: workspace.waiting), task: Self.filled(ask))
        case .working(let agent, let task):
            let subject = agent.isEmpty ? "Working" : "\(agent) is working"
            self = .working([subject, Self.filled(task)].compactMap(\.self).joined(separator: " · "))
        case .finished(let agent, let summary):
            let detail = [Self.filled(agent), Self.filled(summary)].compactMap(\.self).joined(separator: ": ")
            self = .done(detail.isEmpty ? nil : detail)
        case .idle:
            let place = Self.filled(workspace.branch) ?? Self.folderName(workspace.directory)
            let parts = [place, showsMac ? Self.filled(workspace.macName) : nil].compactMap(\.self)
            self = parts.isEmpty ? .none : .plain(parts.joined(separator: " · "))
        }
    }

    /// The line as VoiceOver reads it.
    var spoken: String? {
        switch self {
        case .needsYou(let phrase, let task): [phrase, task].compactMap(\.self).joined(separator: ", ")
        case .working(let text), .plain(let text): text
        case .done(let detail): ["Done", detail].compactMap(\.self).joined(separator: ", ")
        case .none: nil
        }
    }

    static func waitingPhrase(agent: String, waiting: Workspace.Waiting?) -> String {
        guard !agent.isEmpty else { return "Needs you" }
        return switch waiting {
        case .permission: "\(agent) is asking permission"
        case .question: "\(agent) has a question"
        case nil: "\(agent) is waiting"
        }
    }

    /// A folder as a row names it: its last component, "Home" for the home folder.
    static func folderName(_ directory: String?) -> String? {
        guard var path = filled(directory) else { return nil }
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        if path == "~" { return "Home" }
        return path.split(separator: "/").last.map(String.init) ?? path
    }

    private static func filled(_ text: String?) -> String? {
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }
}

/// A workspace row's second line.
struct WorkspaceStatusLine: View {
    let line: WorkspaceLine

    var body: some View {
        content
            .font(Typeface.rowSubtitle)
            .contentTransition(.opacity)
    }

    @ViewBuilder private var content: some View {
        switch line {
        case .needsYou(let phrase, let task):
            emphasized(phrase, then: task)
        case .working(let text):
            ShimmeringText(Text(text))
        case .done(let detail):
            emphasized("Done", then: detail)
        case .plain(let text):
            Text(text).foregroundStyle(Palette.label2)
        case .none:
            EmptyView()
        }
    }

    /// The words that say what happened, in the primary color and semibold, then the rest.
    private func emphasized(_ words: String, then rest: String?) -> Text {
        let strong = Text(words).foregroundStyle(Palette.label).fontWeight(.semibold)
        guard let rest else { return strong }
        return Text("\(strong)\(Text(" · " + rest).foregroundStyle(Palette.label2))")
    }
}
