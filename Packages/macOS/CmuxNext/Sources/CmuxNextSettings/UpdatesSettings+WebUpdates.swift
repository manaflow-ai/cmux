public import CmuxNextPageContract

nonisolated extension UpdatesSettings: WebUpdatesSettingsProviding {
    public var channelRawValue: String { channel.rawValue }
    public var notifyRawValue: String { notify.rawValue }
    public var meteredNetworkRawValue: String { meteredNetwork.rawValue }
    public var webInEffectRawValue: String { webInEffect.rawValue }
}
