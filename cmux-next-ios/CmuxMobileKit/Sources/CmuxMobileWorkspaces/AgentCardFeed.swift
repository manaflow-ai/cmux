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
    /// The chat's file among the card pictures kept on disk (`AgentCardKeptPictures`); nil: none
    /// is kept for it (no account).
    @ObservationIgnored var pictureID: AgentCardPictureID?
    /// The key of the picture this launch wrote to disk for the chat: a picture read back in
    /// the same looks is that one, and is not drawn again.
    @ObservationIgnored var onDisk: AgentCardRasterKey?
    /// The key the card asked for last (`AgentCardRasterizer.want`): a kept picture of another
    /// layout is not the card's.
    @ObservationIgnored var wanted: AgentCardRasterKey?
    /// Its kept picture is being read from disk (a few milliseconds): the card shows its
    /// ground, not a page of transcript it would lay out only to replace.
    var keptReading = false
    /// The kept picture the card showed until the chat as it is now was drawn over it, held
    /// for the dissolve between the two (`AgentCardKeptPictures.fade`), and how many times one
    /// was replaced (the dissolve's trigger).
    private(set) var outgoing: UIImage?
    private(set) var replacements = 0
    /// When the feed was made (`CACurrentMediaTime`).
    @ObservationIgnored let madeAt = CACurrentMediaTime()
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

    /// A kept picture on screen gives way to a drawn one: the old picture stays over the new
    /// for the length of their dissolve.
    func dissolve(from old: UIImage) {
        outgoing = old
        replacements += 1
        let replacement = replacements
        Task { @MainActor [weak self] in
            // The dissolve's length, not synchronization: the old picture is let go after it.
            try? await Task.sleep(for: .seconds(AgentCardKeptPictures.fade + 0.1))
            guard let self, self.replacements == replacement else { return }
            self.outgoing = nil
        }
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
