/// Why a question card may ask at all. A question card interrupts the person, so it is only for the choices
/// an agent must never make alone, and for the one-time setup questions; every other choice the agent makes
/// itself and names in its report. A question with any other reason is refused and stays code.
public enum ChatCardReason: String, Sendable, Hashable, CaseIterable {
    /// It spends money (a purchase, a plan, a paid machine).
    case money
    /// A legal matter (a license, terms, a contract).
    case legal
    /// It deletes data or cannot be undone (a force push, removing machines).
    case destructive
    /// It needs a credential, a sign-in or access only the person can give.
    case credential
    /// A one-time setup question (which account, which folder).
    case setup
}
