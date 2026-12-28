import CmuxNextBrowserCore
import Foundation
import Testing

nonisolated struct BrowserJSValueJSONTests {
    @Test func jsonDataRoundTripsAndRejectsNonFiniteNumbers() throws {
        let value: BrowserJSValue = .object([
            "type": .string("move"),
            "seq": .number(42),
            "zero": .number(-0.0),
            "x": .number(12.5),
            "ok": .bool(true),
            "none": .null,
            "items": .array([.string("a\"b"), .number(1)]),
        ])
        let data = try #require(value.jsonData())
        let parsed = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(parsed["type"] as? String == "move")
        #expect((parsed["seq"] as? NSNumber)?.intValue == 42)
        #expect((parsed["x"] as? NSNumber)?.doubleValue == 12.5)
        #expect(parsed["ok"] as? Bool == true)
        #expect(parsed["none"] is NSNull)
        #expect(BrowserJSValue.object(["bad": .number(.nan)]).jsonData() == nil)
        #expect(BrowserJSValue.object(["bad": .number(.infinity)]).jsonData() == nil)
    }
}
