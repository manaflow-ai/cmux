#if os(iOS)
import SwiftUI
import UIKit

enum EngineTextSizing {
    private static let categories: [UIContentSizeCategory] = [
        .extraSmall,
        .small,
        .medium,
        .large,
        .extraLarge,
        .extraExtraLarge,
        .extraExtraExtraLarge,
        .accessibilityMedium,
        .accessibilityLarge,
        .accessibilityExtraLarge,
        .accessibilityExtraExtraLarge,
        .accessibilityExtraExtraExtraLarge,
    ]

    static func contentSizeCategory(
        system: UIContentSizeCategory,
        steps: Int
    ) -> UIContentSizeCategory {
        guard steps != 0, let index = categories.firstIndex(of: system) else { return system }
        return categories[min(categories.count - 1, max(0, index + steps))]
    }
}

extension DynamicTypeSize {
    func engineShifted(by steps: Int) -> DynamicTypeSize {
        guard steps != 0 else { return self }
        let sizes = DynamicTypeSize.allCases
        guard let index = sizes.firstIndex(of: self) else { return self }
        return sizes[min(sizes.count - 1, max(0, index + steps))]
    }
}

private struct CmuxEngineSizeStepsKey: EnvironmentKey {
    static let defaultValue = 0
}

extension EnvironmentValues {
    var cmuxEngineSizeSteps: Int {
        get { self[CmuxEngineSizeStepsKey.self] }
        set { self[CmuxEngineSizeStepsKey.self] = newValue }
    }
}

extension View {
    func engineAppTextSize(steps: Int) -> some View {
        modifier(EngineAppTextSize(steps: steps))
    }

    func cmuxEngineSizing(steps: Int) -> some View {
        environment(\.cmuxEngineSizeSteps, steps)
    }

    func cmuxEngineTextSize(_ isEnabled: Bool = true) -> some View {
        modifier(CmuxEngineTextSize(isEnabled: isEnabled))
    }
}

/// Uses the window trait so the preference reaches sheets and UIKit-hosted cells.
/// Removing the override at zero preserves the reader's system Dynamic Type setting.
private struct EngineAppTextSize: ViewModifier {
    let steps: Int
    @State private var systemCategory = UIApplication.shared.preferredContentSizeCategory

    func body(content: Content) -> some View {
        content
            .onAppear { apply() }
            .onChange(of: steps) { _, _ in apply() }
            .task {
                for await change in NotificationCenter.default.notifications(
                    named: UIContentSizeCategory.didChangeNotification
                ) {
                    systemCategory = change.userInfo?[
                        UIContentSizeCategory.newValueUserInfoKey
                    ] as? UIContentSizeCategory
                        ?? UIApplication.shared.preferredContentSizeCategory
                    apply()
                }
            }
    }

    @MainActor
    private func apply() {
        let category = EngineTextSizing.contentSizeCategory(system: systemCategory, steps: steps)
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
        for window in windows {
            if steps == 0 {
                window.traitOverrides.remove(UITraitPreferredContentSizeCategory.self)
            } else {
                window.traitOverrides.preferredContentSizeCategory = category
            }
        }
    }
}

private struct CmuxEngineTextSize: ViewModifier {
    @SwiftUI.Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @SwiftUI.Environment(\.cmuxEngineSizeSteps) private var codeSteps
    let isEnabled: Bool

    func body(content: Content) -> some View {
        content.dynamicTypeSize(dynamicTypeSize.engineShifted(by: isEnabled ? codeSteps : 0))
    }
}

#endif
