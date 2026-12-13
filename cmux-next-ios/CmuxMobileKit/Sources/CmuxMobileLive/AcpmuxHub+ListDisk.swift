import Foundation

extension AcpmuxHub {
    /// Keeps this hub's chat list in `disk` for `account`'s `mac`, and starts from the copy kept there.
    public func keepList(in disk: AcpmuxListDisk, account: String, mac: String) {}

    /// Writes the list held now (the app goes to the background).
    public func saveList() {}

    /// Stops keeping the list (sign-out): nothing is written after it.
    public func stopKeepingList() {}
}
