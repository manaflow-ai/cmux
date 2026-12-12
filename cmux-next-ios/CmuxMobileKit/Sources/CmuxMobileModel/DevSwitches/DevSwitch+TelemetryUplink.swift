import Foundation

extension DevSwitch {
    /// Sends the Debug build's telemetry to the mobile API's preview dataset (TelemetryEnablement: a Debug build is
    /// quiet unless asked). `CMUX_TELEMETRY_UPLINK=1` in the launch environment does the same; release builds ignore the switch.
    public static let telemetryUplink = DevSwitch("telemetry.uplink", title: "Telemetry uplink", default: "off", [
        "off": "Off (Debug builds send nothing)", "on": "On (send to the preview dataset)",
    ])
}
