/// An error of a settings write that can say the settings' owner refused what was written (a value the setting does not
/// take, a managed or removed key), as opposed to a write that did not reach it or a file it cannot read. The same
/// write is refused again; another setting's is not.
public protocol SettingsEditRefusal: Error {
    var refusesEdit: Bool { get }
}
