#if DEBUG && os(iOS)
import CmuxMobileLive
import Observation
import SwiftUI

/// A Cloud machine's chats (``CloudMachineChatsList``, the screen's own `List`) on fixed chats, for
/// screenshots and UI tests of every state. Launch with `-cmux-mobile-paged-screen cloudchats:SCENARIO`:
/// - `fast`: 600 chats, a page of 100 shown; Show Older Chats adds a page;
/// - `end`: 150 chats; `empty`: none;
/// - `connecting`: the machine never answers (the wait shows); `connectfail`: the connect failed
///   (Retry connects again, then as `fast`);
/// - `live`: 300 chats; the toolbar's Bump (`lab.bump`) has a chat near the top (the 6th, then the
///   7th…) run again, so it moves to the top, as a chat that just ran does.
/// `-cmux-mobile-paged-lab-clean` hides the Bump button for screenshots.
struct CloudChatsGallery: View {
    let scheme: ColorScheme?
    let clean: Bool
    @State private var hub: CloudChatsGalleryHub
    @State private var shown = CloudChatList.pageSize
    @State private var connectingSince = Date.now

    init(scenario: String, scheme: ColorScheme?, clean: Bool) {
        self.scheme = scheme
        self.clean = clean
        _hub = State(initialValue: CloudChatsGalleryHub(scenario: scenario))
    }

    var body: some View {
        NavigationStack {
            Group {
                switch hub.state {
                case .connecting:
                    CloudChatsConnecting(machine: "Build Box", mac: "Studio Mac", since: connectingSince)
                case .failed:
                    CloudChatsConnectFailed(cause: "Studio Mac didn't reach Build Box. Check that the Mac is awake and online.",
                                            retry: { Task { await hub.connect() } })
                case .ready:
                    let listed = hub.newest(shown: shown)
                    CloudMachineChatsList(rows: listed.rows, hasOlder: listed.hasOlder, shown: $shown, select: { _ in })
                }
            }
            .navigationTitle("Build Box")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !clean, hub.scenario == "live" {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(String(localized: "Bump", bundle: .module)) { hub.bump() }
                            .accessibilityIdentifier("lab.bump")
                    }
                }
            }
        }
        .preferredColorScheme(scheme)
        .task { await hub.connect() }
    }
}

/// What the gallery's Cloud machine holds (its chats newest first) and the connect's state, on fixed chats.
@MainActor
@Observable
final class CloudChatsGalleryHub {
    enum Phase { case connecting, failed, ready }

    let scenario: String
    private(set) var state = Phase.connecting
    private var all: [CloudChatsListItem] = []
    @ObservationIgnored private var connects = 0
    @ObservationIgnored private var bumps = 0

    init(scenario: String) { self.scenario = scenario }

    func connect() async {
        connects += 1
        state = .connecting
        if scenario == "connecting" { return }
        // motion: not an animation; the gallery's machine answers after a network-like delay.
        try? await Task.sleep(for: .milliseconds(600))
        if scenario == "connectfail", connects == 1 {
            state = .failed
            return
        }
        switch scenario {
        case "empty": all = []
        case "end": all = (0..<150).map(Self.chat)
        case "live": all = (0..<300).map(Self.chat)
        default: all = (0..<600).map(Self.chat)
        }
        state = .ready
    }

    /// The first `shown` chats, as the screen draws the hub's (``CloudChatList/newest(_:shown:)``).
    func newest(shown: Int) -> (rows: [CloudChatsListItem], hasOlder: Bool) {
        (Array(all.prefix(shown)), all.count > shown)
    }

    /// A chat near the top ran again: it moves to the top with its new prompt.
    func bump() {
        let id = "cc-\(5 + bumps)"
        bumps += 1
        guard let index = all.firstIndex(where: { $0.id == id }) else { return }
        let chat = all.remove(at: index)
        all.insert(CloudChatsListItem(id: chat.id, title: chat.title, prompt: "Ran again (\(bumps)): \(chat.prompt ?? "a new turn")"), at: 0)
    }

    static func chat(_ n: Int) -> CloudChatsListItem {
        let titles = ["Fix the flaky upload test", "Port the sidebar to Rust", "Review the Cloud billing PR", "Draft release notes",
                      "Profile the terminal flood", "Bump the Ghostty submodule", "Triage crash reports", "Write the onboarding copy"]
        let prompts = ["Run the suite again and tell me which test fails first.",
                       "Move the sidebar's sorting rules out of Swift into the core crate, keep the tests green, and open a PR against the feature branch when it builds.",
                       nil,
                       "Look at the diff and list anything that changes behavior.",
                       "Profile 60 seconds of cat on the 6 MB file and attach the trace."]
        return CloudChatsListItem(id: "cc-\(n)", title: "\(titles[n % titles.count]) \(n)", prompt: prompts[n % prompts.count])
    }
}
#endif
