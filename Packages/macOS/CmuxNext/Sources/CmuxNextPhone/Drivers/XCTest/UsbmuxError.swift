public enum UsbmuxError: Error, Sendable, Hashable, CustomStringConvertible {
    /// usbmuxd's result code: 2 the phone is not connected, 3 nothing listens on that port.
    case refused(Int)

    public var description: String {
        switch self {
        case .refused(2): "usbmuxd: the phone is not connected"
        case .refused(3): "usbmuxd: nothing on the phone listens on that port"
        case .refused(let code): "usbmuxd refused the connection (\(code))"
        }
    }
}
