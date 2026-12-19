import Foundation
import Testing
@testable import CmuxSwiftRender

@Suite("Sidebar clock reads")
struct SidebarClockDependencyTests {
    @Test func clockSchemaIsIndependentOfWorkspaceState() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let value = SwiftValue.sidebarClock(now: Date(timeIntervalSince1970: 3661), calendar: calendar)
        #expect(value == .object([
            "time": .string("01:01:01"), "hour": .int(1), "minute": .int(1),
            "second": .int(1), "weekday": .int(5), "epoch": .int(3661),
        ]))
    }

    @Test func commentsStringsAndLexicalShadowingAreNotClockReads() {
        let interpreter = SwiftViewInterpreter()
        let result = interpreter.evaluateWithDependencies("""
        // clock.time would read the clock if it were executable.
        let clock = "local clock"
        Text(clock)
        """, state: ["clock": .object(["time": .string("external")])])
        #expect(result.node?.text == "local clock")
        #expect(result.readDataKeys == [])
        #expect(!result.readsClock)
    }

    @Test func helperAndAliasReadsAreTrackedWhenTheyExecute() {
        let result = SwiftViewInterpreter().evaluateWithDependencies("""
        func title() -> String { return clock.time }
        let label = title()
        Text(label)
        """, state: ["clock": .object(["time": .string("12:34:56")])])
        #expect(result.node?.text == "12:34:56")
        #expect(result.readDataKeys == ["clock"])
        #expect(result.readsClock)
    }

    @Test func conditionalDependenciesAreMeasuredForEachEvaluation() {
        let interpreter = SwiftViewInterpreter()
        let program = interpreter.parse("""
        VStack {
            if showClock { Text(clock.time) }
            else { Text("off") }
        }
        """)
        var state: [String: SwiftValue] = [
            "showClock": .bool(false), "clock": .object(["time": .string("12:34:56")]),
        ]
        let hidden = interpreter.evaluateWithDependencies(program, state: state)
        #expect(hidden.node?.children.first?.text == "off")
        #expect(hidden.readDataKeys == ["showClock"])
        state["showClock"] = .bool(true)
        let visible = interpreter.evaluateWithDependencies(program, state: state)
        #expect(visible.node?.children.first?.text == "12:34:56")
        #expect(visible.readDataKeys == ["showClock", "clock"])
        state["showClock"] = .bool(false)
        #expect(!interpreter.evaluateWithDependencies(program, state: state).readsClock)
    }
}
