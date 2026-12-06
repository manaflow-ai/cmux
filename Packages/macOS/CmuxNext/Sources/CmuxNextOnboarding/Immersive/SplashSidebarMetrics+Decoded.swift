public import Foundation

extension SplashSidebarMetrics {
    /// The metrics the sidebar wrote (`splashSidebarMetricsData`), or nil when `data` is not them.
    public nonisolated static func decoded(from data: Data) -> SplashSidebarMetrics? {
        try? JSONDecoder().decode(SplashSidebarMetrics.self, from: data)
    }
}
