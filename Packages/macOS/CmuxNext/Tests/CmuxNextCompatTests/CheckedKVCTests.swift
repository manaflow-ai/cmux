#if canImport(ObjectiveC)
@testable import CmuxNextCompat
import Foundation
import Testing

/// manaflow-ai/cmux#65913: `webView.setValue(false, forKey: "_addsVisitedLinks")`, guarded by
/// `responds(to: _setAddsVisitedLinks:)`, raised NSUnknownKeyException (KVC looks for
/// `set_addsVisitedLinks:`) and crashed Nightly. CheckedKVC checks KVC's own accessor search, so it
/// skips that key instead of raising, and finds the private accessors through `addsVisitedLinks`.
@Suite struct CheckedKVCTests {
    /// The shape of WKWebView's private `_addsVisitedLinks` property: `_addsVisitedLinks` / `_setAddsVisitedLinks:`.
    final class PrivateFlag: NSObject {
        var stored = true
        @objc func _addsVisitedLinks() -> Bool { stored }
        @objc func _setAddsVisitedLinks(_ value: Bool) { stored = value }
        @objc var isVisible: Bool { true }
    }

    @Test func theNightlyCrashKeyIsSkippedNotRaised() {
        let object = PrivateFlag()
        // KVC's setter search for "_addsVisitedLinks" is set_addsVisitedLinks: / _set_addsVisitedLinks:.
        #expect(!CheckedKVC.hasSetter(object, forKey: "_addsVisitedLinks"))
        #expect(!CheckedKVC.set("_addsVisitedLinks", to: false, on: object))
        #expect(object.stored)
    }

    @Test func theUnprefixedKeyReachesThePrivateAccessors() {
        let object = PrivateFlag()
        #expect(CheckedKVC.set("addsVisitedLinks", to: false, on: object))
        #expect(!object.stored)
        #expect((CheckedKVC.get("addsVisitedLinks", of: object) as? NSNumber)?.boolValue == false)
        // The getter search also tries the key itself.
        #expect((CheckedKVC.get("_addsVisitedLinks", of: object) as? NSNumber)?.boolValue == false)
    }

    @Test func getterSearchFindsIsPrefixAndMissesUnknownKeys() {
        let object = PrivateFlag()
        #expect(CheckedKVC.get("visible", of: object) as? Bool == true)
        #expect(CheckedKVC.get("noSuchKey", of: object) == nil)
        #expect(!CheckedKVC.set("noSuchKey", to: 1, on: object))
        #expect(!CheckedKVC.set("visible", to: false, on: object), "read-only: no setter")
    }

    @Test func accessorNamesMatchKVCsSearch() {
        #expect(CheckedKVC.setterNames(forKey: "drawsBackground") == ["setDrawsBackground:", "_setDrawsBackground:"])
        #expect(CheckedKVC.setterNames(forKey: "_addsVisitedLinks") == ["set_addsVisitedLinks:", "_set_addsVisitedLinks:"])
        #expect(CheckedKVC.getterNames(forKey: "visible") == ["getVisible", "visible", "isVisible", "_visible"])
    }
}
#endif
