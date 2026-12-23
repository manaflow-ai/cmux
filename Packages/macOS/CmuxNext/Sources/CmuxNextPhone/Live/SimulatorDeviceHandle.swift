import Foundation

/// A `SimDevice` handed from the main actor (where ``SimulatorKitRuntime`` finds it) to the bridge's queue.
/// CoreSimulator's SimDevice messages its service from any queue (idb's transports rely on it); the handle
/// keeps it alive by its address, a `Sendable` value, until the read lets go of the handle.
final class SimulatorDeviceHandle: Sendable {
    private let address: UInt

    init(device: NSObject) {
        address = UInt(bitPattern: Unmanaged.passRetained(device).toOpaque())
    }

    /// The device (nil only for a zero address, which `passRetained` never gives).
    var device: NSObject? {
        UnsafeRawPointer(bitPattern: address).map { Unmanaged<NSObject>.fromOpaque($0).takeUnretainedValue() }
    }

    deinit {
        if let pointer = UnsafeRawPointer(bitPattern: address) { Unmanaged<NSObject>.fromOpaque(pointer).release() }
    }
}
