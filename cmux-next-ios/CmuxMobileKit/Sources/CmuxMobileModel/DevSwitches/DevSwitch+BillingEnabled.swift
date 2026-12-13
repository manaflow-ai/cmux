import Foundation

extension DevSwitch {
    /// Plans, prices and StoreKit (BillingGate): off as v1 ships; release builds ignore the switch.
    public static let billingEnabled = DevSwitch("billing.enabled", title: "Billing", default: "off", [
        "off": "Off (as v1 ships)", "on": "On (plans and StoreKit)",
    ])
}
