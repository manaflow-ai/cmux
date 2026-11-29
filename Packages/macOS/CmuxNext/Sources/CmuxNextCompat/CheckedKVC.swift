#if canImport(ObjectiveC)
public import Foundation

/// Key-value coding on a WebKit, AppKit or other system object (often a private key), only through an
/// accessor KVC itself would call. A raw `setValue(_:forKey:)` or `value(forKey:)` whose key KVC cannot
/// resolve raises NSUnknownKeyException, which no Swift code catches: the app dies (SIGTRAP).
///
/// A hand-written `responds(to:)` guard is not enough: it must check the selector KVC derives from the
/// key, not the one the author had in mind. `_addsVisitedLinks` was guarded by `_setAddsVisitedLinks:`,
/// but KVC's setter search for that key is `set_addsVisitedLinks:` and `_set_addsVisitedLinks:`; neither
/// exists, so every agent-driven WebKit tab crashed Nightly (manaflow-ai/cmux#65913). These helpers check
/// exactly the selectors of KVC's own accessor search (NSKeyValueCoding.h, "Accessor Search Patterns"),
/// and skip the call when none exists. `scripts/cmux-next/check-crash-safety.sh` fails on raw KVC in
/// CmuxNext's sources outside this file.
public extension NSObject {
    /// The value of `key`, or nil when the receiver has no getter KVC would find for it.
    func checkedValue(forKey key: String) -> Any? {
        guard hasKVCGetter(forKey: key) else { return nil }
        // crash-allow: KVC calls one of the getters hasKVCGetter just found on the object, so no NSUnknownKeyException.
        return value(forKey: key)
    }

    /// Sets `key` on the receiver when it has a setter KVC would call for it; false (nothing set) otherwise.
    @discardableResult
    func setCheckedValue(_ value: Any?, forKey key: String) -> Bool {
        guard hasKVCSetter(forKey: key) else { return false }
        // crash-allow: KVC calls one of the setters hasKVCSetter just found on the object, so no NSUnknownKeyException.
        setValue(value, forKey: key)
        return true
    }

    /// Whether the receiver has one of the getters KVC's `valueForKey:` tries for `key`:
    /// `get<Key>`, `<key>`, `is<Key>`, `_<key>`.
    func hasKVCGetter(forKey key: String) -> Bool {
        Self.kvcGetterNames(forKey: key).contains { responds(to: Self.kvcSelector($0)) }
    }

    /// Whether the receiver has one of the setters KVC's `setValue:forKey:` tries for `key`:
    /// `set<Key>:`, `_set<Key>:`.
    func hasKVCSetter(forKey key: String) -> Bool {
        Self.kvcSetterNames(forKey: key).contains { responds(to: Self.kvcSelector($0)) }
    }

    internal static func kvcGetterNames(forKey key: String) -> [String] {
        let upper = kvcCapitalized(key)
        return ["get\(upper)", key, "is\(upper)", "_\(key)"]
    }

    internal static func kvcSetterNames(forKey key: String) -> [String] {
        let upper = kvcCapitalized(key)
        return ["set\(upper):", "_set\(upper):"]
    }

    /// KVC upper-cases only the key's first character; `_x` stays `_x` (so `set_x:`, not `_setX:`).
    private static func kvcCapitalized(_ key: String) -> String {
        key.prefix(1).uppercased() + key.dropFirst()
    }

    private static func kvcSelector(_ name: String) -> Selector {
        // crash-allow: making a selector from a string never raises; it is only passed to responds(to:).
        NSSelectorFromString(name)
    }
}
#endif
