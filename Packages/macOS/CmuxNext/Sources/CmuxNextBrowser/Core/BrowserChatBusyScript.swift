import Foundation

/// Whether an AI chat site in a tab is answering (CMUX-2267): the tab shows the working mark while
/// it answers, and an unread dot when an answer ended while the tab was not on screen, until the
/// person looks at it.
public enum BrowserChatAnswer: String, Equatable, Sendable {
    /// No answer running, or the person saw the last one end.
    case idle
    /// The site's own Stop control is on the page.
    case answering
    /// An answer ended while the page was hidden; cleared when the page shows.
    case unseen

    /// A report's payload; nil for anything but the three words (the page is untrusted).
    public init?(payload: String) { self.init(rawValue: payload) }
}

/// The page script behind ``BrowserChatAnswer``, in its own isolated world, main frame only. It
/// runs only on the chat sites in ``hosts`` (elsewhere it returns at once) and reads the site's own
/// Stop control, the one thing every chat site shows exactly while it answers. No polling: a
/// mutation observer of the page wakes it, coalesced to one check per ``checkMilliseconds``, and
/// an answer counts as ended only after the Stop control stayed gone ``settleMilliseconds`` (it
/// blinks between the steps of one answer). It reports only a change. Both engines run it:
/// WebKit through a message handler, Chromium with the renderer paths (fork API 29) through its
/// page channel, like ``BrowserScrollReportScript``.
nonisolated struct BrowserChatBusyScript {
    static let channel = "cmuxChatBusy"
    static let world = "cmuxChatBusy"
    /// The sites (and their subdomains) whose Stop control means "answering".
    static let hosts = ["chatgpt.com", "chat.openai.com", "claude.ai", "gemini.google.com", "aistudio.google.com", "perplexity.ai",
                        "grok.com", "chat.mistral.ai", "chat.deepseek.com", "copilot.microsoft.com", "t3.chat"]
    /// The Stop control: ChatGPT's test id, else a button whose label starts with "Stop" (Claude's
    /// "Stop response", Gemini's "Stop response", Perplexity's "Stop").
    static let stopSelector = #"button[data-testid="stop-button"], button[aria-label="Stop" i], button[aria-label="Stop response" i], button[aria-label="Stop generating" i], button[aria-label="Stop streaming" i], button[aria-label="Stop answering" i]"#
    static let checkMilliseconds = 250
    static let settleMilliseconds = 1_000

    /// The script, with `post` the statement that reports (it may use `state`, one of
    /// ``BrowserChatAnswer``'s words) and `ready` the expression that says the channel exists.
    static func source(post: String, ready: String) -> String {
        let hosts = hosts.map { "'\($0)'" }.joined(separator: ",")
        return """
        (() => {
          const host = location.hostname;
          if (![\(hosts)].some((h) => host === h || host.endsWith('.' + h))) return;
          let told = 'idle', answering = false, check = 0, settle = 0;
          const tell = (state) => {
            if (state === told) return;
            told = state;
            if (\(ready)) { \(post); }
          };
          const stopShown = () => Array.from(document.querySelectorAll('\(stopSelector.replacingOccurrences(of: "'", with: "\\'"))'))
            .some((b) => !b.disabled && b.getClientRects().length > 0);
          const run = () => {
            check = 0;
            if (stopShown()) {
              if (settle) { clearTimeout(settle); settle = 0; }
              answering = true;
              tell('answering');
              return;
            }
            if (!answering || settle) return;
            settle = setTimeout(() => {
              settle = 0;
              if (stopShown()) return;
              answering = false;
              tell(document.hidden ? 'unseen' : 'idle');
            }, \(settleMilliseconds));
          };
          new MutationObserver(() => { if (!check) check = setTimeout(run, \(checkMilliseconds)); })
            .observe(document, { subtree: true, childList: true, attributes: true,
                                 attributeFilter: ['aria-label', 'data-testid', 'disabled', 'hidden', 'class', 'style'] });
          document.addEventListener('visibilitychange', () => { if (!document.hidden && told === 'unseen') tell('idle'); });
        })();
        """
    }
}
