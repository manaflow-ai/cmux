public import AppKit
import CmuxNextCompat
import CmuxNextDesign
public import CmuxNextHomeModel

/// The first-run panel's inputs from the host (`HomeFirstRunView`): shortcuts, agents, the
/// Chief's face and the hero's Debug Settings switch; and the
/// conversation's own notice row.
extension HomeNativeTranscriptView {
    /// A notice about the conversation itself (Home's merge notice): a row of
    /// the transcript, under the newest message; nil removes it.
    public func showConversationNotice(_ text: String?) {
        guard transcript.notice != text else { return }
        transcript.notice = text
        if let text {
            NSAccessibility.post(element: transcript, notification: .announcementRequested, userInfo: [.announcement: text])
        }
    }

    /// The first-run rows' shortcuts and the Switching card's keys, as the
    /// live binding table has them; nil hides one (nil `switching`: no card).
    public func setFirstRunShortcuts(terminal: String?, agent: String?, switching: HomeSwitchKeys?) {
        firstRun.setShortcuts(terminal: terminal, agent: agent, switching: switching)
    }

    /// The agents Start an Agent draws fanned in place of its glyph (`AgentTrio`, most used first); nil draws its glyph.
    public func setFirstRunAgentTrio(_ agents: [String]?) {
        firstRun.agent.agentTrio = agents
    }

    /// Shows the Chief's first-open message above the first-run panel's hero: the welcome or a new
    /// Chief's focus question, as ``ChiefIntroStore`` picks it; the bubble rises in the first time it shows.
    /// - Parameter kind: Which intro shows.
    public func showFirstRunIntro(_ kind: ChiefIntroKind = .welcome) {
        firstRun.setIntro(HomeStrings.chiefIntro(kind))
    }

    /// The Chief's avatar as the host resolved it (its picture, else its profile's text, else nil:
    /// the monogram of its name, "CH" for "Chief"), on the header and the first-run hero.
    public func setChiefAvatar(picture: NSImage?, text: String?) {
        avatarPicture = picture
        avatarText = text
        applyHeroFace()
    }

    /// The letters the header's monogram shows now (its text, else its name's initials, "CH" for
    /// "Chief"), for another view of the same Chief (the settings card) to match it.
    public var shownMonogram: String { transcript.shownInitials }

    /// The first-run hero wears the header's face: its picture, its text, else its name's monogram.
    func applyHeroFace() {
        firstRun.hero.setAvatar(picture: avatarPicture, text: avatarText, name: headerTitle ?? "")
    }

    /// Whether the first-run panel offers Import Workspaces from Classic cmux: classic left workspaces not here yet.
    public func setFirstRunOffersClassic(_ offers: Bool) {
        firstRun.setOffersClassic(offers)
    }

    /// The user's agents for the first-run panel's glance (the host maps
    /// them from the tab status the strip and the sidebar draw); empty lists
    /// none.
    public func setFirstRunAgents(_ agents: [HomeAgentGlance]) {
        firstRun.setAgents(agents)
    }
}
