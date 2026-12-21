import ActivityKit
import CmuxMobileSurfaces
import SwiftUI
import WidgetKit

/// The cmux Live Activity extension: one activity per Mac ("Agents on <Mac>"), the most urgent
/// agent leading. The app and the service start and update it (`MacActivityAttributes`); this
/// extension only draws it, on the Lock Screen (also StandBy and the Watch Smart Stack) and in
/// the Dynamic Island.
///
/// The Agent Widgets extension (cmux#84834, `Widgets/`, `CmuxMobileWidgetExtension`) has its
/// own `WidgetBundle`. When both land, `MacActivityWidget()` can move into that bundle's body and
/// this target can go, as long as the merged extension also compiles `SurfaceIntents` and links
/// `CmuxMobileSurfaces`.
@main
struct CmuxLiveActivityBundle: WidgetBundle {
    var body: some Widget {
        MacActivityWidget()
    }
}

struct MacActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: MacActivityAttributes.self) { context in
            MacActivityContentView(attributes: context.attributes, state: context.state, isStale: context.isStale)
        } dynamicIsland: { context in
            MacActivityIsland.make(look: ActivityLook(attributes: context.attributes, state: context.state),
                                   isStale: context.isStale)
        }
        // The Watch Smart Stack and CarPlay draw the small family.
        .supplementalActivityFamilies([.small, .medium])
    }
}

/// The content closure's view: the Lock Screen banner, or the small layout where the system
/// asks for it (Watch Smart Stack, CarPlay).
struct MacActivityContentView: View {
    let attributes: MacActivityAttributes
    let state: MacActivityAttributes.ContentState
    let isStale: Bool

    @Environment(\.activityFamily) private var family

    var body: some View {
        let look = ActivityLook(attributes: attributes, state: state)
        switch family {
        case .small:
            MacActivitySmallView(look: look, isStale: isStale)
                .widgetURL(look.route.url)
        default:
            MacActivityLockScreenView(look: look, isStale: isStale)
                .widgetURL(look.route.url)
        }
    }
}
