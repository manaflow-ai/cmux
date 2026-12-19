import SwiftUI

/// "Try Linux on This iPhone": the on-device Linux experiment's entry where no Mac is paired yet (Connect
/// your Mac in setup, the empty Workspaces list). A secondary capsule, under or beside the page's own action.
public struct OnDeviceLinuxOfferButton: View {
    let action: () -> Void

    public init(action: @escaping () -> Void) { self.action = action }

    public var body: some View {
        SecondaryCapsule("Try Linux on This iPhone", systemImage: "terminal", action: action)
            .accessibilityHint(Text("Opens a small Linux that runs on this iPhone, with a terminal and an agent."))
            .accessibilityIdentifier("ondevice-linux.offer")
    }
}
