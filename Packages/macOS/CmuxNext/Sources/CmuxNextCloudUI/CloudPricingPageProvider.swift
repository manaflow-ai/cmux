import CmuxNextPages
import CmuxNextPageContract
import Foundation

/// Host bridge for the Cmd+Shift+P Cloud pricing sheet (`cmux.cloudPricing.*`,
/// webviews/src/pages/cloud-pricing/CloudPricingSheetPage.tsx).
@MainActor
final class CloudPricingPageProvider: PageProvider {
    private let onReady: @MainActor (CGFloat) -> Void
    private let onSubscribe: @MainActor (String) -> Void
    private let onSeeAll: @MainActor () -> Void
    private let onClose: @MainActor () -> Void
    private var spentGesture: TimeInterval?

    init(
        onReady: @escaping @MainActor (CGFloat) -> Void,
        onSubscribe: @escaping @MainActor (String) -> Void,
        onSeeAll: @escaping @MainActor () -> Void,
        onClose: @escaping @MainActor () -> Void
    ) {
        self.onReady = onReady
        self.onSubscribe = onSubscribe
        self.onSeeAll = onSeeAll
        self.onClose = onClose
    }

    func call(_ op: String, params: JSONValue, context: PageCallContext) async throws -> JSONValue {
        switch op {
        case "cmux.cloudPricing.ready":
            if let height = params["height"]?.doubleValue, height > 0 {
                onReady(CGFloat(height))
            }
            return .null
        case "cmux.cloudPricing.subscribe":
            guard let plan = params["plan"]?.stringValue,
                  ["next_plus", "next_pro", "next_max", "pro", "max"].contains(plan) else {
                throw PageError.invalidParams("plan")
            }
            guard context.page == PageDescriptor.cloudPricing.id,
                  let gesture = context.gestureEvent, gesture != spentGesture else {
                throw PageError(code: "cmux.page.gesture_required", message: PageError.failedMessage)
            }
            spentGesture = gesture
            onSubscribe(plan)
            return .object(["opened": .bool(true)])
        case "cmux.cloudPricing.seeAll":
            onSeeAll()
            return .null
        case "cmux.cloudPricing.close":
            onClose()
            return .null
        default:
            throw PageError.unknownOp(op)
        }
    }
}
