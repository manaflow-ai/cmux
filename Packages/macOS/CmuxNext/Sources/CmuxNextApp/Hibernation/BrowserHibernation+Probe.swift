import CmuxNextBrowser
import CmuxNextControl
import CmuxNextHibernation
import Foundation

extension BrowserHibernation {
    /// Asks hidden page `tab` what it does (`PageProbe`). Runs no page code: whether a `beforeunload`
    /// handler would ask is learned only right before a discard (`asksBeforeUnload`).
    static func probe(_ tab: any BrowserTab, within limit: Duration = .seconds(2)) async -> PageProbe {
        do {
            let (value, busy) = try await ControlDeadline.shared.run(method: "hibernation.probe", deadline: .now + limit) { @MainActor in
                (try await tab.evaluate(BrowserPageBusy.fieldProbeScript, world: .isolated, gesture: .cmux), try await tab.pageBusy())
            }
            guard case .string(let json) = value, let data = json.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Bool] else { return unanswered(tab) }
            // The recorder knows the person's edits (`BrowserPageBusy`); a page loaded before it compares every field.
            return PageProbe(playingMedia: PageProbe.tabPlays(tab.state.media, muted: tab.state.isAudioMuted) || (object["media"] ?? true), mediaSession: PageProbe.resumable(tab.state.media), editedForm: busy.editedForm ?? object["form"] ?? true,
                             mediaPlays: PageProbe.plays(tab.state.media) || (object["plays"] ?? false), capturing: busy.capturing, webAudio: busy.audio, beforeUnload: busy.beforeUnload,
                             unloadHandler: busy.unloadHandler, webRTC: busy.webRTC,
                             connectedDevice: busy.connectedDevice, unreadableFrame: busy.unreadableFrame)
        } catch {
            return unanswered(tab)
        }
    }

    /// A page that did not answer (`PageProbe.unanswered`).
    static func unanswered(_ tab: any BrowserTab) -> PageProbe { .unanswered(media: tab.state.media, muted: tab.state.isAudioMuted) }
}

extension TabContentCache {
    /// ``BrowserHibernation/batch(_:)`` when hibernation runs, else `body` as it is.
    func hibernationBatch(_ body: () -> Void) { if let hibernation { hibernation.batch(body) } else { body() } }
}
