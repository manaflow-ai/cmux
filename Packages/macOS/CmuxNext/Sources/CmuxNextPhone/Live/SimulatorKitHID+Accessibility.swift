import Foundation

/// The simulator's accessibility tree through CoreSimulator's accessibility bridge
/// (``SimulatorAccessibilityBridge``), on the Xcode this loaded SimulatorKit from.
extension SimulatorKitHID: SimulatorAccessibilityReading {
    public nonisolated var isAccessibilityAvailable: Bool { accessibilityBridge.isAvailable }

    public nonisolated func accessibilityTree(of udid: String) async throws -> PhoneElement {
        try await accessibilityBridge.tree(try await bootedDevice(udid))
    }

    public nonisolated func accessibilityElement(at point: PhonePoint, of udid: String) async throws -> PhoneElement? {
        try await accessibilityBridge.element(at: point, try await bootedDevice(udid))
    }

    private func bootedDevice(_ udid: String) throws -> SimulatorDeviceHandle {
        SimulatorDeviceHandle(device: try runtime.device(udid))
    }
}
