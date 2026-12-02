import Foundation

/// Catalog rows whose feature this build removed with the Cloud machines (`palette.openCloudPane`, the Cloud
/// page as a pane) and the Artifacts page (`artifacts.show`), while the shared action catalog still lists them.
/// Each one still unbound when the App has bound its handlers is a typed "unavailable" placeholder, left out of
/// every context menu, so the App's handler coverage holds (a Debug build stops at launch on an unbound pane
/// action) and no menu offers a row that cannot run. A real bind made before this runs is kept.
@MainActor
public struct RemovedFeaturePlaceholders {
    public init() {}
    public static let ids: [ActionID] = ["palette.openCloudPane", "artifacts.show"]

    public static var reason: String {
        String(localized: "removedFeature.unavailable", defaultValue: "This build of cmux doesn't include this feature.", bundle: .localizedModule)
    }

    public static func bind(into registry: ActionRegistry) {
        let unbound = Set(registry.unboundActionIDs(in: HandlerCoverage.categories))
        for id in ids where unbound.contains(id) {
            registry.bindUnavailable(id, reason: reason)
            ActionTargetVisibility.hide(id, in: registry) { _ in true }
        }
    }
}
