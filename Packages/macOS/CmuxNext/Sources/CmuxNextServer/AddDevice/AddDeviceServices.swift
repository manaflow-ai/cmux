/// What the Add Device card asks of the app, so its flow runs the same in tests with fakes.
public struct AddDeviceServices {
    /// `cmux device list --json`; nil when the CLI is missing or failed.
    public var list: () async -> DeviceListing?
    /// Adds a computer the network knows: the Add Machine card on `address`, started at once.
    public var addComputer: (_ address: String, _ name: String) -> Void
    /// Add Machine with an empty field: a computer reached by a name the network does not list.
    public var addByName: () -> Void
    /// The Add Server card's code field.
    public var enterCode: () -> Void
    /// The app's New Cloud Machine flow (sign-in first when signed out).
    public var newCloudMachine: () -> Void
    public var installTailscale: () -> Void
    public var copy: (String) -> Void
    /// The one-line join's calls; nil when the app offers no join (the way does not show and ssh stays first).
    public var machineJoin: () -> MachineJoinService?
    /// Copies a secret line: plain text marked concealed and transient, so clipboard managers skip it.
    public var copyConcealed: (String) -> Void
    /// The app's Sign In, for a join line refused signed out.
    public var signIn: () -> Void
    /// Opens the Pair Another Machine card; nil while signed out (the join line's ticket shows
    /// instead). Read at each opening.
    public var pairAnotherMachine: () -> (() -> Void)?
    /// Optional direct handoff when a normalized pairing code was already entered inside Add a Device.
    /// When nil, falls back to ``enterCode``.
    public var submitCode: ((String) -> Void)?

    public init(list: @escaping () async -> DeviceListing?, addComputer: @escaping (String, String) -> Void,
                addByName: @escaping () -> Void, enterCode: @escaping () -> Void, newCloudMachine: @escaping () -> Void = {},
                copy: @escaping (String) -> Void, installTailscale: @escaping () -> Void = {},
                machineJoin: @escaping () -> MachineJoinService? = { nil },
                copyConcealed: @escaping (String) -> Void = { _ in },
                signIn: @escaping () -> Void = {}, pairAnotherMachine: @escaping () -> (() -> Void)? = { nil },
                submitCode: ((String) -> Void)? = nil) {
        self.list = list
        self.addComputer = addComputer
        self.addByName = addByName
        self.enterCode = enterCode
        self.newCloudMachine = newCloudMachine
        self.copy = copy
        self.installTailscale = installTailscale
        self.machineJoin = machineJoin
        self.copyConcealed = copyConcealed
        self.signIn = signIn
        self.pairAnotherMachine = pairAnotherMachine
        self.submitCode = submitCode
    }
}
