import Foundation
import CmuxNextCompat

extension NativePopupModel {
    /// Decodes the generated wire model without silently dropping unsupported rows.
    public static func decode(_ params: [String: Any]) -> NativePopupModel? {
        guard JSONSerialization.isValidJSONObject(params),
              let data = try? JSONSerialization.data(withJSONObject: params),
              let model = try? JSONCoders.decode(Self.self, from: data), model.isValid else { return nil }
        return model
    }

    /// The host rejects malformed identities, geometry and recursive control descriptions. The
    /// rules (bounds, unique ids, slider and column shapes) are cmux-design-core's `popup.validate`.
    public var isValid: Bool {
        DesignCore.value("popup.validate", self, as: Verdict.self, else: Verdict(valid: false)).valid
    }

    private nonisolated struct Verdict: Decodable { let valid: Bool }
}
