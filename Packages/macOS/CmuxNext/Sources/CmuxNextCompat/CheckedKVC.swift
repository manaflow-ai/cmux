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
// lint:allow namespace-type: the one KVC entry point check-crash-safety.sh names; an NSObject extension would
// put get/set on every object's completion list.
public enum CheckedKVC {
    /// The value of `key`, or nil when `object` has no getter KVC would find for it.
    public static func get(_ key: String, of object: NSObject) -> Any? {
        guard hasGetter(object, forKey: key) else { return nil }
        // crash-allow: KVC calls one of the getters hasGetter just found on the object, so no NSUnknownKeyException.
        return object.value(forKey: key)
    }

    /// Sets `key` on `object` when it has a setter KVC would call for it; false (nothing set) otherwise.
    @discardableResult
    public static func set(_ key: String, to value: Any?, on object: NSObject) -> Bool {
        guard hasSetter(object, forKey: key) else { return false }
        // crash-allow: KVC calls one of the setters hasSetter just found on the object, so no NSUnknownKeyException.
        object.setValue(value, forKey: key)
        return true
    }

    /// Whether `object` has one of the getters KVC's `valueForKey:` tries for `key`:
    /// `get<Key>`, `<key>`, `is<Key>`, `_<key>`.
    public static func hasGetter(_ object: NSObject, forKey key: String) -> Bool {
        getterNames(forKey: key).contains { object.responds(to: selector($0)) }
    }

    /// Whether `object` has one of the setters KVC's `setValue:forKey:` tries for `key`:
    /// `set<Key>:`, `_set<Key>:`.
    public static func hasSetter(_ object: NSObject, forKey key: String) -> Bool {
        setterNames(forKey: key).contains { object.responds(to: selector($0)) }
    }

    static func getterNames(forKey key: String) -> [String] {
        let upper = capitalized(key)
        return ["get\(upper)", key, "is\(upper)", "_\(key)"]
    }

    static func setterNames(forKey key: String) -> [String] {
        let upper = capitalized(key)
        return ["set\(upper):", "_set\(upper):"]
    }

    /// KVC upper-cases only the key's first character; `_x` stays `_x` (so `set_x:`, not `_setX:`).
    private static func capitalized(_ key: String) -> String {
        key.prefix(1).uppercased() + key.dropFirst()
    }

    private static func selector(_ name: String) -> Selector {
        // crash-allow: making a selector from a string never raises; it is only passed to responds(to:).
        NSSelectorFromString(name)
    }
}
#endif
