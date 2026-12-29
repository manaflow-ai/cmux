#if DEBUG
/// DEBUG ONLY: `debug.envSecretsPlayground` (Command Palette > Environment Secrets Playground,
/// DEV builds): opens ``EnvSecretsPlayground``. Its `variant` argument (1 to 3) picks the direction,
/// `state` (0 to 9) the state and `dark` the look; none keeps what the window shows.
@MainActor
public struct EnvSecretsPlaygroundAction {
    /// The action's id.
    public static let id = "debug.envSecretsPlayground"

    private let playground = EnvSecretsPlayground()

    public init() {}

    /// Opens the playground with optional direction, state, and dark mode overrides, reusing this action's window.
    public func show(variant: Int? = nil, state: Int? = nil, dark: Bool? = nil) {
        playground.show(direction: variant, state: state, dark: dark)
    }
}
#endif
