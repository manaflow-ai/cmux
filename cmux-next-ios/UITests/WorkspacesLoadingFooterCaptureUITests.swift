import XCTest

/// `WorkspacesLoadingFooterGallery`: the real Workspaces list in the mock rig with the loading
/// footer under its rows, one look per scene (`WorkspacesLoadingFooterProto`, DEBUG only).
///
/// - `testStills`: each look in light and dark, on the first page (9 rows) and scrolled to the
///   footer under 40 rows.
/// - `testBatches<Look>`: one look while batches land (4 rows every 1.5 s), for a video run
///   (`ios-live test test ui=WorkspacesLoadingFooterCaptureUITests/testBatchesSpinner video`).
final class WorkspacesLoadingFooterCaptureUITests: UIStateCaptureCase {
    typealias C = UIStateCaptureCase
    private static let looks = ["spinner", "count", "shimmer", "skeleton"]
    private static let group = "Workspaces loading footer"

    private static func env(_ look: String, shown: Int, every: Double = 0) -> [String: String] {
        [
            "CMUX_MOBILE_LIST_SCREEN": "workspaces", "CMUX_MOBILE_LIST_COUNT": "1487", "CMUX_MOBILE_LIST_PASSES": "0",
            "CMUX_MOBILE_LOADING_FOOTER": look, "CMUX_MOBILE_LOADING_FOOTER_SHOWN": "\(shown)",
            "CMUX_MOBILE_LOADING_FOOTER_BATCH": "4", "CMUX_MOBILE_LOADING_FOOTER_EVERY": "\(every)",
        ]
    }

    private static let list = ["-cmux-mobile-tab", "workspaces"]

    @MainActor
    func testStills() {
        capture(Self.looks.flatMap { look in
            [
                Scene(group: Self.group, id: "\(look)-first-page", args: Self.list, env: Self.env(look, shown: 9), settle: 4),
                Scene(group: Self.group, id: "\(look)-40-rows-bottom", args: Self.list, env: Self.env(look, shown: 40), settle: 4) { app in
                    C.scrollDown(app, times: 6)
                },
            ]
        })
    }

    @MainActor
    private func batches(_ look: String) {
        capture([
            Scene(group: Self.group, id: "\(look)-batches", args: Self.list, env: Self.env(look, shown: 9, every: 1.5),
                  looks: [.light], settle: 2,
                  frames: [("\(look)-batch-0", 0.5), ("\(look)-batch-1", 2.2), ("\(look)-batch-2", 3.7), ("\(look)-batch-3", 5.2),
                           ("\(look)-batch-4", 6.7)]),
        ])
    }

    @MainActor func testBatchesSpinner() { batches("spinner") }
    @MainActor func testBatchesCount() { batches("count") }
    @MainActor func testBatchesShimmer() { batches("shimmer") }
    @MainActor func testBatchesSkeleton() { batches("skeleton") }
}
