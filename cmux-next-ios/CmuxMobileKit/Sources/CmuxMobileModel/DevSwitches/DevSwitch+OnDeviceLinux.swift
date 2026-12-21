import Foundation

extension DevSwitch {
    /// Linux on this iPhone (CmuxMobileSandbox): before a Mac is paired, Connect your Mac and the empty
    /// Workspaces list offer a small Linux that runs on the phone (v86 in WebKit), in a real terminal tab,
    /// with an agent that runs commands in it. Experiment; DEV builds only carry the guest.
    public static let ondeviceLinux = DevSwitch("onboarding.ondeviceLinux", title: "Linux on This iPhone", default: "off", [
        "off": "Off", "on": "On (offered before a Mac is paired)",
    ])
}
