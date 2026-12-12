#if os(iOS)
import SwiftUI

extension SettingsFeatureRows {
    /// Developer → Session Timeline: the verbose session timeline's switch and what the iPhone holds of it
    /// (``SessionTimelinePage``). Builds without a Developer section draw the row through
    /// ``SessionTimelineDeveloperSection``, for granted accounts only.
    static let sessionTimeline = SettingsFeatureRows(id: "sessionTimeline", placement: .developer, rows: { _ in
        AnyView(SessionTimelineRow())
    }, destination: { _ in
        AnyView(SessionTimelinePage())
    })
}
#endif
