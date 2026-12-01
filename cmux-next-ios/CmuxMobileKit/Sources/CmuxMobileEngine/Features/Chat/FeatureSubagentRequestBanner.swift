#if os(iOS)
import SwiftUI

struct FeatureSubagentRequestBanner: View {
    let children: [OrchestrationV2SubagentRequestTarget]
    let onOpenThread: @MainActor (String) -> Void

    var body: some View {
        if let child = children.first {
            Button {
                onOpenThread(FeatureScopedID.thread(environmentID: child.environmentID, wireID: child.threadID))
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "hand.raised")
                    Text(OrchestrationV2SubagentRequests.childInputsTitle(children))
                        .font(EngineTypography.control)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .font(EngineTypography.supporting)
                }
                .foregroundStyle(Color.white)
                .frame(minHeight: EngineMetrics.minimumTapTarget)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open \(child.request == .approval ? "approval" : "question") from \(child.title)")
            .accessibilityIdentifier("thread-subagent-request")
        }
    }
}

#endif
