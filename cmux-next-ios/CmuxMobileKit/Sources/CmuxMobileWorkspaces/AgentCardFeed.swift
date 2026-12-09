#if os(iOS)
import CmuxTabsKit
import CmuxMobileAgentChat
import CmuxMobileBrowserStream
import CmuxMobileDesign
import CmuxMobileLinkFFI
import CmuxMobileModel
import CmuxMobileScreenSharing
import Observation
import QuartzCore
import OSLog
import SwiftUI
import UIKit

/// An agent card's turns: the chat's last two, copied when they change
/// while the card may follow (`follows`), else marked stale and copied on
/// `catchUp()`. Changes coalesce to one copy per main-queue turn.
@MainActor
@Observable
final class AgentCardFeed {
    private(set) var turns: [AgentTurn] = []
    /// The card's picture and what it was drawn from (`AgentCardRasterizer`).
    var raster: (key: AgentCardRasterKey, image: UIImage)?
    /// A key whose rows a picture cannot draw (math, a web view: `AgentChatPreview.drawsAsStill`):
    /// the card stays live for it, and the rasterizer does not try it again.
    @ObservationIgnored var liveOnly: AgentCardRasterKey?
    @ObservationIgnored let store: AgentChatStore
    /// The chat changed since the last copy.
    @ObservationIgnored private(set) var stale = false
    @ObservationIgnored private var generation = 0
    /// Copies made (tests).
    @ObservationIgnored private(set) var pulls = 0
    /// The chat went stale (once per copy): the source schedules a catch-up.
    @ObservationIgnored var onStale: (@MainActor () -> Void)?

    init(store: AgentChatStore) {
        self.store = store
        pull()
    }

    /// Copies the chat's turns if they changed since the last copy. The
    /// source calls this at most once a second after a change while the grid
    /// rests (`WorkspaceTabsSource.chatChanged`): a card is a still of its page,
    /// like a terminal's, not a live view of a streaming chat.
    func catchUp() {
        if stale { pull() }
    }

    private func pull() {
        generation += 1
        let generation = generation
        pulls += 1
        stale = false
        let latest = withObservationTracking {
            Array(store.turns.suffix(2))
        } onChange: { [weak self] in
            // Only a flag: no work per streamed token.
            MainActor.assumeIsolated {
                guard let self, self.generation == generation, !self.stale else { return }
                self.stale = true
                self.onStale?()
            }
        }
        if latest != turns { turns = latest }
    }
}
#endif
