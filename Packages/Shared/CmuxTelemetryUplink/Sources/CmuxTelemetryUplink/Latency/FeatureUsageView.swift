#if canImport(SwiftUI)
public import SwiftUI

extension View {
    /// Counts this view's time on screen as `feature`'s usage (``FeatureUsage``): it begins when
    /// the view appears and ends when it disappears. Counters only.
    public func tracksFeatureUsage(_ feature: FeatureUsage.Feature) -> some View {
        modifier(FeatureUsageModifier(feature: feature))
    }
}

private struct FeatureUsageModifier: ViewModifier {
    let feature: FeatureUsage.Feature
    @State private var slot = FeatureUsage.Slot()

    func body(content: Content) -> some View {
        content
            .onAppear { slot.show(feature) }
            .onDisappear { slot.show(nil) }
    }
}
#endif
