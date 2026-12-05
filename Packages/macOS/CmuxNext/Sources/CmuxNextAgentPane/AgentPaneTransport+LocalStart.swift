import Foundation

extension AgentPaneTransport {
    /// Whether a frame's folders outside the pane's roots are taken without the person's gesture: a
    /// new chat on this Mac (`session/new`, never a folder harness, whose program comes from that
    /// folder). Gating it on the Send's gesture refused the person's own Send ("This folder is
    /// outside the folders this pane may use", cmux#74853) whenever another frame of the same Send
    /// spent that gesture first (a held permission mode or effort pick, a folder pick) or a loaded
    /// Mac delivered the start past the gesture's lifetime. The home folder and above stay refused
    /// (``AcpmuxPathPolicy/Refusal/outsideIsHomeOrAbove``), and acpmux still asks its trust question
    /// for a folder it does not trust. A gesture, if any, still goes with the start to its first prompt.
    static func startsFreely(_ facts: Facts) -> Bool {
        facts.startsLocalSession && !facts.harnessEnable
    }
}
