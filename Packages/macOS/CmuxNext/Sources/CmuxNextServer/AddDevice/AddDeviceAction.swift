/// What a control of the Add Device card does. One path for the click and the key.
public nonisolated enum AddDeviceAction: Equatable, Sendable {
    /// Add a computer the network lists (way ``AddDeviceWay/network``).
    case pick(DeviceListing.Available)
    /// Add Machine with an empty field, for a computer the network does not list.
    case otherComputer
    /// Create a cmux Cloud VM (the app's New Cloud Machine; sign-in first when signed out).
    case newCloudMachine
    /// Open the code field (way ``AddDeviceWay/code``).
    case enterCode
    /// Copy the setup line of the chosen platform.
    case installTailscale
    case copyLine
    /// Copy the one-line join (way ``AddDeviceWay/joinLine``), concealed from clipboard managers.
    case copyJoinLine
    /// Mint the first join line, with the name typed (a line is made only on this click).
    case makeJoinLine
    /// Mint a new join line (an expired or failed one is never shown again).
    case newJoinLine
    /// The app's Sign In (a join line refused because nobody is signed in).
    case signIn
    /// Hand off to the Pair Another Machine card (way ``AddDeviceWay/joinLine`` while signed in): the
    /// new machine runs `cmux pair CODE` and the person confirms its words, with no ssh.
    case pairAnotherMachine
    /// Open or close Advanced, where the ssh way (``AddDeviceWay/network``) sits.
    case toggleAdvanced
    /// Push into the pairing-code input subview inside Add a Device.
    case openCode
    /// Push into the install-on-a-new-device subview inside Add a Device.
    case openInstall
    /// Push into the Connect over SSH subview (way ``AddDeviceWay/network``), as the web sheet's
    /// Connect over SSH row does.
    case openNetwork
    /// Return to the root screen of Add a Device.
    case back
    /// Copy the primary signed-out terminal install/pair command from the root screen.
    case copyPrimaryCommand
    case done
    case cancel
}
