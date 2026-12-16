import CmuxNextSettings
import Foundation

/// What the Splash page and the app share about the intro's timeline: its zero, the cues that wait for the
/// page's takeover, the page's messages about it, and the page's own frame count for the timing log.
/// ``ImmersiveOnboardingState`` owns one; the page provider writes it and ``SplashIntroTakeover`` acts on it.
@MainActor
final class SplashIntroTimeline {
    /// The Splash page's intro is up. `showsNow`: the page draws it from this message on; false when it
    /// joins the opening terminal's timeline and asks for the terminal's place with `onShown`.
    var onMounted: ((_ showsNow: Bool) -> Void)?
    /// A page that joined the opening terminal's intro asks for the terminal's place.
    var onShown: (() -> Void)?
    /// The overlay page's script runs: its first state read.
    var onPageBooted: (() -> Void)?
    /// The wall-clock zero (ms since 1970) of the intro the opening terminal plays while the Splash page
    /// loads; nil when none plays. The page's first `splashIntroMounted` takes it and joins that timeline.
    var leadInEpochMs: Double?
    /// The cues of a page that joined the opening terminal's intro, from its takeover on. They wait for
    /// the takeover: the app starts them with the rest of the page's timeline.
    var joinCues: [OnboardingSoundEngine.SplashCue] = []
    /// The intro timeline's zero (Unix ms) that the page and the sound count from.
    var epochMs: Double?
    /// The page's count of its intro frames (`splashSettled`), written with the Splash timing log.
    private var frameReport: String?
    private var navStartEpochMs: Double?

    /// The intro cues the app plays itself (``OnboardingSoundEngine/splashScheduledCues``), as the page names them.
    static let nativeCues = OnboardingSoundEngine.splashScheduledCues.map(\.rawValue)
    /// From the app's answer to the intro's first frame: three frames at 60 Hz, more than the answer's way back.
    private static let startLeadMs: Double = 48

    /// A new presentation: nothing of the last intro stays.
    func reset() {
        frameReport = nil
        navStartEpochMs = nil
        epochMs = nil
        endLeadIn()
    }

    /// The opening terminal's intro is over: a later Splash page starts its own timeline.
    func endLeadIn() {
        leadInEpochMs = nil
        joinCues = []
    }

    /// The page's `splashIntroMounted`. The page hands over its whole cue timeline once (`entries`) and
    /// holds its first frame for the answer: the timeline's zero, and whether it joins the opening terminal.
    func pageMounted(cues entries: [JSONValue]?, sound: OnboardingSoundEngine) -> JSONValue? {
        guard let entries else {
            leadInEpochMs = nil
            onMounted?(true)
            return nil
        }
        var cues = entries.compactMap { entry -> OnboardingSoundEngine.SplashCue? in
            guard let raw = entry["cue"]?.stringValue, let cue = OnboardingSoundEngine.Cue(rawValue: raw),
                  let atMs = entry["at"]?.doubleValue else { return nil }
            return OnboardingSoundEngine.SplashCue(cue: cue, atMs: atMs)
        }
        if let leadInEpochMs {
            // The opening terminal already plays the intro's first part (``SplashIntroLeadIn``), with its
            // sounds. The page joins that timeline and asks for the terminal's place at `showAtMs`. Its
            // own cues wait: the page holds on the printed banner until the app has it on screen, and
            // the app then starts the rest of the timeline and these cues together.
            self.leadInEpochMs = nil
            let showAtMs = SplashIntroLeadIn.pageShowAtMs
            cues.removeAll { $0.atMs < showAtMs } // these play since the terminal's start
            joinCues = cues
            epochMs = leadInEpochMs
            onMounted?(false)
            return ["epochMs": .number(leadInEpochMs), "joined": .bool(true), "showAtMs": .number(showAtMs)]
        }
        // No intro plays yet (a replay, or Reduce Motion at launch). The start time is a moment ahead, so
        // the answer is back and the page is on screen when it comes; the audio engine and the page then
        // both count from it.
        let epochMs = Date().timeIntervalSince1970 * 1000 + Self.startLeadMs
        self.epochMs = epochMs
        onMounted?(true)
        sound.scheduleSplashCues(cues, epochMs: epochMs)
        return ["epochMs": .number(epochMs)]
    }

    /// The page's `splashSettled`: its own count of its intro frames, for the timing log.
    func pageSettled(_ params: JSONValue) {
        guard let frames = params["frames"]?.doubleValue else { return }
        let field: (String) -> Int = { Int(params[$0]?.doubleValue ?? -1) }
        frameReport = "frames=\(Int(frames)) slow=\(field("slowFrames")) verySlow=\(field("verySlowFrames")) maxFrame=\(field("maxFrameMs"))ms startLag=\(field("startLagMs"))ms"
        guard let navStart = params["navStartEpochMs"]?.doubleValue else { return }
        navStartEpochMs = navStart
        frameReport? += " navRespEnd=\(field("navResponseEndMs"))ms navDcl=\(field("navDclMs"))ms res=\(field("resCount")) resEnd=\(field("resEndMs"))ms stageMount=\(field("stageMountMs"))ms introAsk=\(field("introAskMs"))ms introBegin=\(field("introBeginMs"))ms"
    }

    /// The timing log's lines for the page's frame report, on the clock that starts at `presentStart`.
    func settledLogLines(presentStart: CFAbsoluteTime) -> [String] {
        guard let frameReport else { return [] }
        guard let navStartEpochMs, presentStart > 0 else { return [frameReport] }
        return [frameReport, "navStart=\(Int(navStartEpochMs - (presentStart + kCFAbsoluteTimeIntervalSince1970) * 1000))ms"]
    }
}
