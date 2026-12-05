import CmuxNextBrowserCore
import Foundation
import JavaScriptCore
import Testing
@testable import CmuxNextBrowser

/// Measure over design mode (CMUX-2253, ``BrowserMeasureScript``): its arithmetic run for real in
/// JavaScriptCore, the script cmux evaluates, and the runtime's messages as the app reads them.
@Suite struct BrowserMeasureScriptTests {
    /// The runtime's `MeasureMath`, alone: distances, snapping and numbers written out need no page.
    static func math() throws -> JSContext {
        let source = try BrowserMeasureScript().runtime()
        let start = try #require(source.range(of: "var MeasureMath = (function () {"))
        let end = try #require(source.range(of: "\n})();\n", range: start.upperBound..<source.endIndex))
        let context = try #require(JSContext())
        context.evaluateScript(String(source[start.lowerBound..<end.upperBound]))
        #expect(context.exception == nil)
        return context
    }

    static func json(_ context: JSContext, _ script: String) throws -> String {
        let value = try #require(context.evaluateScript("JSON.stringify(\(script))")?.toString())
        #expect(context.exception == nil, "\(script)")
        return value
    }

    @Test func twoBoxesSideBySideAreTheGapApart() throws {
        let context = try Self.math()
        // 100 wide at 0, the next one starting at 124: one line, 24 long, at the shared middle.
        let lines = try Self.json(context, "MeasureMath.distances({x:0,y:0,w:100,h:40},{x:124,y:0,w:50,h:40}).map(function(l){return [l.v,l.dash]})")
        #expect(lines == "[[24,false]]")
    }

    @Test func aBoxInsideAnotherMeasuresItsFourInsets() throws {
        let context = try Self.math()
        let lines = try Self.json(context, "MeasureMath.distances({x:16,y:8,w:68,h:24},{x:0,y:0,w:100,h:40}).map(function(l){return l.v})")
        #expect(lines == "[8,8,16,16]", "padding 8 16 as four lines from the inner box to the outer one")
    }

    @Test func numbersAreWrittenAsCSSWritesThem() throws {
        let context = try Self.math()
        #expect(try Self.json(context, "MeasureMath.fmt(12.345)") == "\"12.3\"")
        #expect(try Self.json(context, "MeasureMath.fmt(-0.01)") == "\"0\"", "no minus zero")
        #expect(try Self.json(context, "MeasureMath.fmt(24, 16)") == "\"1.5rem\"")
        #expect(try Self.json(context, "MeasureMath.sides(8,16,8,16)") == "\"8 16\"")
        #expect(try Self.json(context, "MeasureMath.sides(4,4,4,4)") == "\"4\"")
        #expect(try Self.json(context, "MeasureMath.hex('rgba(10, 132, 255, 0.5)')") == "\"#0a84ff80\"")
        #expect(try Self.json(context, "MeasureMath.hex('rgb(0, 0, 0)')") == "\"#000000\"")
    }

    @Test func aGuideSnapsToTheNearestEdgeInReach() throws {
        let context = try Self.math()
        let marks = "[{at:100,name:'left'},{at:106,name:'middle'}]"
        #expect(try Self.json(context, "MeasureMath.snap(104, \(marks), 4)") == #"{"at":106,"name":"middle"}"#)
        #expect(try Self.json(context, "MeasureMath.snap(150, \(marks), 4)") == #"{"at":150,"name":null}"#, "out of reach: the value itself")
    }

    @Test func theEnableScriptInstallsTheRuntimeOnceAndOffIsHarmless() throws {
        let context = try #require(JSContext())
        context.evaluateScript("var window = globalThis;")
        let script = try BrowserMeasureScript().enableScript(.init(on: false))
        #expect(context.evaluateScript(script)?.toBool() == true)
        #expect(context.exception == nil)
        #expect(context.evaluateScript("typeof globalThis.__cmuxMeasureRun")?.toString() == "function")
        context.evaluateScript(BrowserMeasureScript.offScript)
        #expect(context.exception == nil, "off with nothing on the page does nothing")
    }

    @Test func theRuntimeCarriesItsLicenseAndNoUpstreamNames() throws {
        let source = try BrowserMeasureScript().runtime()
        #expect(source.contains("Licensed under the Apache License, Version 2.0"))
        #expect(source.contains("Modified by Manaflow"))
        #expect(source.contains("__cmuxMeasure"))
        #expect(source.contains("messageHandlers.cmuxDesignMode"), "it posts through design mode's handler, on both engines")
    }

    static func message(_ object: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    }

    @Test func copyForAgentIsACardOfItsOwnWithTheBoxForTheCrop() throws {
        let page = URL(string: "https://example.com/pricing?plan=pro")
        let data = Self.message(["type": "measure", "k": "copy", "text": "`div.card` on example.com/pricing", "name": "div.card",
                                 "path": "main > div.card", "rect": ["x": 10, "y": 20, "w": 300, "h": 120], "viewport": 1280])
        guard case .copy(let card) = try #require(BrowserMeasureScript.message(data, pageURL: page)) else {
            Issue.record("not a copy")
            return
        }
        #expect(card.name == "div.card · example.com")
        #expect(card.text.hasPrefix("`div.card`"))
        #expect(card.bounds == CGRect(x: 10, y: 20, width: 300, height: 120))
        #expect(card.viewportWidth == 1280)
        #expect(card.selector == "main > div.card")
        #expect(card.id.hasPrefix("measure-"))
        #expect(card.id != BrowserDesignModeCard.id(selector: "main > div.card", pageURL: page),
                "a design mode pick of the same element keeps its own chip")
    }

    @Test func theRuntimesOtherMessages() {
        #expect(BrowserMeasureScript.message(Self.message(["type": "measure", "k": "off"]), pageURL: nil) == .off)
        #expect(BrowserMeasureScript.message(Self.message(["type": "measure", "k": "snap"]), pageURL: nil) == .snap)
        #expect(BrowserMeasureScript.message(Self.message(["type": "measure", "k": "guides", "guides": ["v:120", "h:48.5", "x:1", "v:nan"]]),
                                             pageURL: nil) == .guides(["v:120", "h:48.5"]))
        #expect(BrowserMeasureScript.message(Self.message(["type": "measure", "k": "dock", "dock": "{}"]), pageURL: nil) == .dock)
        #expect(BrowserMeasureScript.message(Self.message(["type": "snapshot"]), pageURL: nil) == nil, "design mode's own")
        #expect(BrowserMeasureScript.isRequest(Self.message(["type": "measure_requested"])))
        #expect(!BrowserMeasureScript.isRequest(Self.message(["type": "exit_requested"])))
    }

    @Test func guidesAreKeptPerPageNotPerQuery() {
        var kept = BrowserMeasureGuides()
        kept.keep(["v:120"], for: URL(string: "http://localhost:3000/app?tab=1"))
        #expect(kept.guides(for: URL(string: "http://localhost:3000/app?tab=2#x")) == ["v:120"])
        #expect(kept.guides(for: URL(string: "http://localhost:3001/app")).isEmpty, "another port is another page")
        kept.keep([], for: URL(string: "http://localhost:3000/app"))
        #expect(kept.guides(for: URL(string: "http://localhost:3000/app")).isEmpty, "Clear Guides forgets the page")
        for n in 0...BrowserMeasureGuides.limit { kept.keep(["h:1"], for: URL(string: "http://site\(n).test/")) }
        #expect(kept.guides(for: URL(string: "http://site0.test/")).isEmpty, "the page changed longest ago goes first")
        #expect(kept.guides(for: URL(string: "http://site\(BrowserMeasureGuides.limit).test/")) == ["h:1"])
    }
}
