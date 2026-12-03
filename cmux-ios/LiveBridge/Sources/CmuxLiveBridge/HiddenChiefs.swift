import CmuxDomain
import Foundation

/// The Chiefs the person deleted from the list on this phone (Delete Conversation from List).
///
/// Nothing in the old layer hides a Chief, and nothing is deleted anywhere: this is a note kept
/// in this phone's preferences per account, of each hidden Chief and its newest message's time
/// when it was hidden. A Chief with a newer message lists again.
@MainActor
final class HiddenChiefs {
    private let defaults: UserDefaults
    private let key: String
    /// Chief id to its last activity (seconds since 1970; 0: none) when it was hidden.
    private var hiddenAt: [String: Double]

    init(accountID: String, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        key = "cmux.live.hiddenChiefs.\(accountID)"
        hiddenAt = (defaults.dictionary(forKey: key) as? [String: Double]) ?? [:]
    }

    /// Whether `chief` stays off the list. One with a newer message than when it was hidden is
    /// no longer hidden.
    func hides(_ chief: Chief) -> Bool {
        guard let at = hiddenAt[chief.id] else { return false }
        if let newest = chief.lastActivity?.timeIntervalSince1970, newest > at {
            hiddenAt[chief.id] = nil
            save()
            return false
        }
        return true
    }

    func hide(_ chief: Chief) {
        hiddenAt[chief.id] = chief.lastActivity?.timeIntervalSince1970 ?? 0
        save()
    }

    func showAll() {
        guard !hiddenAt.isEmpty else { return }
        hiddenAt = [:]
        save()
    }

    private func save() {
        if hiddenAt.isEmpty { defaults.removeObject(forKey: key) } else { defaults.set(hiddenAt, forKey: key) }
    }
}
