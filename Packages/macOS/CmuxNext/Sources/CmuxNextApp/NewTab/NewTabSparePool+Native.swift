import AppKit
import CmuxNextAgentPane

/// The native New Tab page's spare (`tabs.nativeNewTabPage`): made, taken and claimed (``NewTabSparePool``).
extension NewTabSparePool {
    /// Makes the native spare now, parked in the target window (no-op when the setting is off, a
    /// spare is parked, held empty, pressured, or no window is the target). The warm timer calls it; tests call it directly.
    func warmNative() {
        guard wantsNative, nativeSpare == nil, !pressured, !held, let content = target?.contentView else { return }
        park(in: content)
        let host = BenchSpans.measure("pool.makeNativeSpare") {
            NativeNewTabView.hosted(NativeNewTabModel(page: NewTabPage.sparePage(services), actions: NativeNewTabActions()))
        }
        host.frame = parking.bounds
        host.autoresizingMask = [.width, .height]
        parking.addSubview(host)
        host.layoutSubtreeIfNeeded()
        nativeSpare = host
    }

    /// The parked native spare for the new tab `key`, out of the parking view, or nil (the page is made
    /// cold). The pane's view for `key` claims it (``claimNative(_:)``); the next spare follows when input is quiet.
    func takeNative(for key: String) -> NativeNewTabHostingView? {
        guard let host = nativeSpare else { if pressured { scheduleWarm() }; return nil } // the warm asks the level again
        defer { refills.afterOpen(shown: nil, still: nil) }
        nativeSpare = nil
        host.removeFromSuperview()
        // One opening at a time: a spare an earlier open took but no pane claimed (its tab closed first) goes.
        nativeAdoptions = [key: host]
        return host
    }

    /// Tab `key` shows a spare already made (its showing builds nothing: the presentation budget allows it now).
    func hasNativeAdoption(_ key: String) -> Bool { nativeAdoptions[key] != nil }

    /// The spare taken for tab `key`, once.
    func claimNative(_ key: String) -> NativeNewTabHostingView? { nativeAdoptions.removeValue(forKey: key) }
}
