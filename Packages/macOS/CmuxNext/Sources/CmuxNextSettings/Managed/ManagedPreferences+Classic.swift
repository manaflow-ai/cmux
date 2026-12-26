import OSLog

/// The locks of a profile written for classic cmux (cmux#86216).
nonisolated extension ManagedPreferences {
    /// What each key in ``legacyDomain`` turns off when it is `true`. The rule is cmux-config's
    /// `managed::classic`; this copy only names the keys to read and stands in when Rust gives no
    /// answer (``withoutRust(_:)``). A test holds the two equal, key by key.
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
    func addingClassic(
        _ lookup: (String) -> (value: JSONValue, forced: Bool)?,
        rust: (String, JSONValue) throws -> JSONValue = SettingsRust.call
    ) -> ManagedPreferences {
        var classic: [String: JSONValue] = [:]
        for key in Self.classicKeys.keys {
            if let found = lookup(key), found.forced { classic[key] = found.value }
        }
        guard !classic.isEmpty else { return self }
        let request: JSONValue = ["forced": .object(forced), "classic": .object(classic)]
        guard case .object(let merged)? = (try? rust("managed.classic", request))?["forced"] else {
            _ = Self.logWithoutRust
            return withoutRust(classic)
        }
        return ManagedPreferences(forced: merged, recommended: recommended)
    }

    /// An administrator's lock never goes away because an answer failed: the same locks, set here.
    private func withoutRust(_ classic: [String: JSONValue]) -> ManagedPreferences {
        var result = self
        for (key, value) in classic.sorted(by: { $0.key < $1.key }) {
            switch Self.classicKeys[key] {
            case .kept?:
                result.forced[key] = forced[key] ?? value
            case .lock? where value == .bool(true):
                result.forced[key] = forced[key] ?? value
            case .settingOff(let setting)? where value == .bool(true):
                result.forced[setting] = forced[setting] ?? .bool(false)
            case .features(let names)? where value == .bool(true):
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

    /// One line per launch: the values are read again at every settings load.
    private static let logWithoutRust: Void = Logger(subsystem: "com.cmuxterm.app.next", category: "settings")
        .error("managed.classic gave no answer; the classic profile's locks are applied without it")
}
