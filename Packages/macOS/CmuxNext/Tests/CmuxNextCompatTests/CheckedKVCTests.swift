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
        #expect(!object.hasKVCSetter(forKey: "_addsVisitedLinks"))
        #expect(!object.setCheckedValue(false, forKey: "_addsVisitedLinks"))
        #expect(object.stored)
    }

    @Test func theUnprefixedKeyReachesThePrivateAccessors() {
        let object = PrivateFlag()
        #expect(object.setCheckedValue(false, forKey: "addsVisitedLinks"))
        #expect(!object.stored)
        #expect((object.checkedValue(forKey: "addsVisitedLinks") as? NSNumber)?.boolValue == false)
        // The getter search also tries the key itself.
        #expect((object.checkedValue(forKey: "_addsVisitedLinks") as? NSNumber)?.boolValue == false)
    }

    @Test func getterSearchFindsIsPrefixAndMissesUnknownKeys() {
        let object = PrivateFlag()
        #expect(object.checkedValue(forKey: "visible") as? Bool == true)
        #expect(object.checkedValue(forKey: "noSuchKey") == nil)
        #expect(!object.setCheckedValue(1, forKey: "noSuchKey"))
        #expect(!object.setCheckedValue(false, forKey: "visible"), "read-only: no setter")
    }

    @Test func accessorNamesMatchKVCsSearch() {
        #expect(NSObject.kvcSetterNames(forKey: "drawsBackground") == ["setDrawsBackground:", "_setDrawsBackground:"])
        #expect(NSObject.kvcSetterNames(forKey: "_addsVisitedLinks") == ["set_addsVisitedLinks:", "_set_addsVisitedLinks:"])
        #expect(NSObject.kvcGetterNames(forKey: "visible") == ["getVisible", "visible", "isVisible", "_visible"])
    }
}
#endif
