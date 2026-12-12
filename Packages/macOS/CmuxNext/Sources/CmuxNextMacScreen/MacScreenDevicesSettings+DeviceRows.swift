import CmuxNextDevices
import Foundation

extension MacScreenDevicesSettings {
    /// A hub push also refreshes audit history. Reuse the previous card's rows so an audit
    /// refresh does not validate every signing key and cross the Rust bridge for every device.
    @MainActor final class DeviceRows {
        private struct Entry {
            let device: HubDevice
            let seen: String?
            let row: State.Device
        }

        private var previous: [String: Entry] = [:]
        private var language: Bundle?

        func clear() {
            previous.removeAll()
        }

        func render(this: HubDevice?, others: [HubDevice], permissions: [HubPermission],
                    build: @MainActor (HubDevice, Bool, String?) -> State.Device = MacScreenDevicesSettings.device(for:isMe:seen:))
            -> (this: State.Device?, others: [State.Device]) {
            let bundle = Bundle.localizedModule
            if language !== bundle {
                clear()
                language = bundle
            }
            // Match DeviceHub.scope's first match and default. Read current permissions even on cache hits.
            let scopes = Dictionary(permissions.map { ($0.viewerId, $0.scope) }, uniquingKeysWith: { first, _ in first })
            var next: [String: Entry] = [:]
            next.reserveCapacity(others.count + 1)
            func row(_ device: HubDevice, isMe: Bool) -> State.Device {
                // The presence rule ignores timestamps online. Offline, the words can change
                // with the clock even when the timestamp itself has not changed.
                let seen = device.online ? nil : device.lastSeenAt?.formatted(.relative(presentation: .named))
                var input = device
                input.lastSeenAt = nil
                let entry: Entry
                if let old = previous[device.id], old.device == input, old.seen == seen, old.row.thisDevice == isMe {
                    entry = old
                } else {
                    entry = Entry(device: input, seen: seen, row: build(device, isMe, seen))
                }
                next[device.id] = entry
                var result = entry.row
                result.access = isMe ? nil : (scopes[device.id] ?? .full).rawValue
                return result
            }
            let local = this.map { row($0, isMe: true) }
            let remote = others.map { row($0, isMe: false) }
            previous = next
            return (local, remote)
        }
    }
}
