import Foundation

/// A pane's size and its window's last output, from one row of ``listCommand``.
///
/// find-window reads every pane on a host with one ``listCommand`` before it reads any
/// text. Two snapshots that are equal mean the pane printed nothing and was not resized
/// or cleared in between, so text read after the first is still current at the second.
struct RemoteTmuxPaneActivity: Equatable, Sendable {
    let historySize: Int
    let paneWidth: Int
    let paneHeight: Int
    let isAlternateScreen: Bool
    /// `#{window_activity}`: when the pane's window last had output, in whole seconds of
    /// the tmux server's clock.
    let windowActivity: Int

    /// Lists every pane on the server, one row each. A window linked into several
    /// sessions lists its panes once per session.
    static let listCommand =
        "list-panes -a -F \"#{pane_id} #{history_size} #{pane_width} #{pane_height} #{alternate_on} #{window_activity}\""

    /// Parses ``listCommand``'s reply by pane id, skipping rows it can't read.
    static func byPane(_ lines: [String]) -> [Int: RemoteTmuxPaneActivity] {
        var panes: [Int: RemoteTmuxPaneActivity] = [:]
        for line in lines {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard fields.count == 6,
                  fields[0].hasPrefix("%"),
                  let paneId = Int(fields[0].dropFirst()),
                  let historySize = Int(fields[1]), historySize >= 0,
                  let paneWidth = Int(fields[2]), paneWidth > 0,
                  let paneHeight = Int(fields[3]), paneHeight > 0,
                  fields[4] == "0" || fields[4] == "1",
                  let windowActivity = Int(fields[5])
            else { continue }
            panes[paneId] = RemoteTmuxPaneActivity(
                historySize: historySize,
                paneWidth: paneWidth,
                paneHeight: paneHeight,
                isAlternateScreen: fields[4] == "1",
                windowActivity: windowActivity
            )
        }
        return panes
    }
}
