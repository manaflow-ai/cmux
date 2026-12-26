/// The locks of a profile written for classic cmux (cmux#86216).
nonisolated extension ManagedPreferences {
    /// What each key in ``legacyDomain`` turns off when it is `true`. cmux-config's
    /// `managed::classic` has the same rule for the daemon and the CLI; both are tested against
    /// its `classic_cases.json`.
    static let classicKeys: [String: ClassicEffect] = [
        "DisableAutoUpdate": .kept, "DisableTelemetry": .kept, "SocketControlMode": .kept,
        "BrowserURLAllowlist": .kept, "BrowserAllowLocalhost": .kept, "BrowserAllowLocalFiles": .kept,
        "DisableTLSTrustBypass": .lock, "DisableFileTransfer": .lock,
        "DisableDeviceDiscovery": .lock, "DisableAICredentialUpload": .lock,
        "DisableCloud": .features(["cloud"]),
        "DisableComputerUse": .features(["computerUse"]),
        "DisableRemoteConnections": .features(["remoteHosts", "cloud"]),
        "DisableCustomSidebars": .features(["apps"]),
        "DisableRemoteControl": .settingOff("mobile.allowIPhoneConnections"),
        "DisableIncomingDeviceAccess": .settingOff("mobile.allowIPhoneConnections"),
        "DisableIrohNetworking": .settingOff("mobile.allowIPhoneConnections"),
        "DisableEmbeddedBrowser": .settingOff("browser.enabled"),
    ]

    /// The kept keys that are switches.
    private static let keptSwitches: Set = ["BrowserAllowLocalFiles", "BrowserAllowLocalhost", "DisableAutoUpdate", "DisableTelemetry"]
    /// Keys that also turned off looking for other computers in classic.
    private static let discoveryOff: Set = ["DisableIrohNetworking", "DisableRemoteConnections", "DisableRemoteControl"]

    /// A switch as classic read it: a boolean, or the number 1 or 0.
    private static func classicSwitch(_ value: JSONValue) -> Bool? {
        switch value {
        case .bool(let on): on
        case .number(1): true
        case .number(0): false
        default: nil
        }
    }

    enum ClassicEffect {
        /// 2.0 reads the key under its own name, whatever its value.
        case kept
        /// 2.0 reads the key under its own name, taken only when `true`.
        case lock
        case features([String])
        case settingOff(String)
    }

    /// These values with the forced classic ones added. `lookup` answers a key's value in
    /// ``legacyDomain`` and whether it is forced: that is the app's own domain, so any other value
    /// could be the person's.
    func addingClassic(_ lookup: (String) -> (value: JSONValue, forced: Bool)?) -> ManagedPreferences {
        var classic: [String: JSONValue] = [:]
        for key in Self.classicKeys.keys {
            if let found = lookup(key), found.forced { classic[key] = found.value }
        }
        var result = self
        for (key, value) in classic.sorted(by: { $0.key < $1.key }) {
            let isOn = Self.classicSwitch(value) == true
            if isOn, Self.discoveryOff.contains(key) {
                result.forced["DisableDeviceDiscovery"] = forced["DisableDeviceDiscovery"] ?? .bool(true)
            }
            switch Self.classicKeys[key] {
            case .kept?:
                let kept = Self.keptSwitches.contains(key) ? Self.classicSwitch(value).map(JSONValue.bool) : nil
                result.forced[key] = forced[key] ?? kept ?? value
            case .lock? where isOn:
                result.forced[key] = forced[key] ?? .bool(true)
            case .settingOff(let setting)? where isOn:
                result.forced[setting] = forced[setting] ?? .bool(false)
            case .features(let names)? where isOn:
                // A value of another type already turns every feature off.
                guard case .array(let list) = result.forced["DisabledFeatures"] ?? [] else { continue }
                let missing = names.map(JSONValue.string).filter { !list.contains($0) }
                result.forced["DisabledFeatures"] = .array(list + missing)
            default:
                continue
            }
        }
        return result
    }
}
