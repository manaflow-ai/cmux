#if os(iOS)
import QuartzCore
import SwiftUI

/// With `-cmux-strip-probe` (UI tests), the strip's landings (`StripLandingLog`) as one JSON
/// label, `tabs.strip.probe`: which page each landing found already live, and when it was usable.
/// Nothing runs without the argument.
@MainActor
@Observable
final class StripProbe {
    static let shared: StripProbe? = ProcessInfo.processInfo.arguments.contains("-cmux-strip-probe") ? StripProbe() : nil

    private(set) var text = "{}"
    /// The tab on screen while the New Tab chip's menu shows (the strip sets it as it lands there).
    @ObservationIgnored var keptID: String?
    @ObservationIgnored private var log = StripLandingLog()

    private static var now: Double { CACurrentMediaTime() }

    func update(_ change: (inout StripLandingLog, Double) -> Void) {
        change(&log, Self.now)
        let json = log.json
        if json != text { text = json }
    }
}

extension StripProbe {
    static func note(_ change: (inout StripLandingLog, Double) -> Void) {
        shared?.update(change)
    }
}

/// Marks a tab's live page for the probe while it is mounted.
struct StripProbeMount: ViewModifier {
    let id: String

    func body(content: Content) -> some View {
        if StripProbe.shared != nil {
            content
                .onAppear { StripProbe.note { log, now in log.mounted(id, at: now) } }
                .onDisappear { StripProbe.note { log, _ in log.unmounted(id) } }
        } else {
            content
        }
    }
}

/// The probe's label (invisible, for UI tests).
struct StripProbeLabel: View {
    var body: some View {
        if let probe = StripProbe.shared {
            Text(probe.text)
                .lineLimit(1)
                .frame(width: 4, height: 4)
                .clipped()
                .opacity(0.02)
                .allowsHitTesting(false)
                .accessibilityIdentifier("tabs.strip.probe")
                .accessibilityLabel(probe.text)
        }
    }
}
#endif
