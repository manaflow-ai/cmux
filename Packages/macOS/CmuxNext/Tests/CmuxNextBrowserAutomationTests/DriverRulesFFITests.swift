import Foundation
import Testing
@testable import CmuxNextBrowserAutomation

/// The driver's rules answered by Rust (cmux-browser-rules `driver.rs`) keep the texts and
/// meanings the Swift copy had.
@Suite struct DriverRulesFFITests {
    private func params(_ fields: [String: DriverJSON]) throws -> DriverParams {
        try DriverParams(method: "page.goto", json: .object(fields))
    }

    /// Untyped `throws`: a trailing closure's thrown type is inferred as `any Error`.
    private func message(_ body: () throws -> Void) -> String? {
        do {
            try body()
            return nil
        } catch let error as DriverError {
            return error.message
        } catch {
            return "unexpected error: \(error)"
        }
    }

    @Test func paramsMustBeAnObjectOrNull() throws {
        #expect(message { () throws(DriverError) in _ = try DriverParams(method: "page.goto", json: .string("x")) } == "page.goto: params must be an object")
        let empty = try DriverParams(method: "page.goto", json: .null)
        #expect(!empty.has("url"))
    }

    @Test func readsNameTheMethodFieldAndType() throws {
        let call = try params(["url": .number(1), "flag": .string("yes"), "list": .array([.string("a"), .number(2)])])
        #expect(message { () throws(DriverError) in _ = try call.string("url") } == "page.goto: url: expected a string, got a number")
        #expect(message { () throws(DriverError) in _ = try call.string("missing") } == "page.goto: missing: expected a string")
        #expect(message { () throws(DriverError) in _ = try call.bool("flag") } == "page.goto: flag: expected a boolean, got a string")
        #expect(message { () throws(DriverError) in _ = try call.strings("list") } == "page.goto: list: expected an array of strings, got an array")
        #expect(message { () throws(DriverError) in _ = try call.array("flag") } == "page.goto: flag: expected an array, got a string")
    }

    @Test func nullReadsAsAbsent() throws {
        let call = try params(["url": .null, "flag": .null])
        #expect(!call.has("url"))
        #expect(call["url"] == nil)
        #expect(try call.optionalString("url") == nil)
        #expect(try call.bool("flag", default: true))
        #expect(try call.strings("url").isEmpty)
    }

    @Test func readsReturnTheirValues() throws {
        let call = try params(["url": .string("https://a.test"), "n": .number(2.5), "on": .bool(true),
                               "names": .array([.string("a"), .string("b")]), "items": .array([.number(1), .object([:])])])
        #expect(try call.string("url") == "https://a.test")
        #expect(try call.number("n") == 2.5)
        #expect(try call.bool("on"))
        #expect(try call.strings("names") == ["a", "b"])
        #expect(try call.array("items") == [.number(1), .object([:])])
        #expect(try call.timeout() == .seconds(30))
        #expect(try call.timeout(default: .milliseconds(250)) == .milliseconds(250))
    }

    @Test func aNonFiniteNumberIsRefused() throws {
        let call = try params(["n": .number(.nan), "timeoutMs": .number(.infinity)])
        #expect(message { () throws(DriverError) in _ = try call.number("n") } == "page.goto: n: expected a finite number, got a number")
        #expect(message { () throws(DriverError) in _ = try call.timeout() } == "page.goto: timeoutMs: expected a finite number, got a number")
    }

    @Test func theTimeoutMessageNamesItsSeconds() {
        #expect(CallDeadline.deadline(milliseconds: 1_500, what: "frame.evaluate").message
            == "frame.evaluate: Timeout 1.5 seconds exceeded")
        #expect(DriverParams.duration(milliseconds: 1_499.6) == .milliseconds(1_500))
    }

    @Test func groupMetadataCannotRedirectTheOpen() {
        let group: DriverJSON = .object(["session": .string("s1"), "label": .string("Review"), "callerWorkspace": .string("other")])
        let place = AutomationTabPlace(.object(["callerGroup": group, "callerWorkspace": .string("here")]))
        #expect(place.groupSession == "s1")
        #expect(place.groupLabel == "Review")
        #expect(place.workspace == "here")
        #expect(place.terminal == nil)
        #expect(AutomationTabPlace(.object([:])).groupSession == nil)
        #expect(AutomationTabPlace(.object(["callerGroup": .object(["session": .string("")])])).groupSession == nil)
    }

    @Test func tabPlaceReadsWorkspaceAndTerminal() {
        let place = AutomationTabPlace(.object(["callerWorkspace": .string("w1"), "callerTerminal": .string("t1"), "url": .string("")]))
        #expect(place.workspace == "w1")
        #expect(place.terminal == "t1")
        let none = AutomationTabPlace(.object(["callerWorkspace": .string(""), "callerTerminal": .number(1)]))
        #expect(none.workspace == nil)
        #expect(none.terminal == nil)
    }
}
