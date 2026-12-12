import Foundation
import Testing
@testable import CmuxTelemetryUplink

@Suite struct FeatureUsageTests {
    let time = ScriptedClock()
    let sink = Sink()
    let clock: ForegroundClock
    let usage: FeatureUsage

    init() {
        clock = time.foregroundClock()
        usage = FeatureUsage(clock: clock, submit: sink.submit)
    }

    private func seconds(_ value: Double) { time.advance(value) }

    @Test func aFeatureOnScreenAccruesSecondsAndOneSession() throws {
        usage.begin(.terminal)
        seconds(30)
        usage.end(.terminal)
        seconds(10)
        usage.flush()

        let record = try #require(sink.records.first)
        #expect(record.kind == .usageWindow)
        #expect(record.number("terminal_s") == 30)
        #expect(record.number("terminal_sessions") == 1)
        #expect(record.number("foreground_s") == 40)
        #expect(record.number("chat_s") == nil)
    }

    @Test func overlappingFeaturesBothAccrueAndNestedUseOfOneCountsOnce() throws {
        usage.begin(.terminal)
        seconds(10)
        usage.begin(.files)      // a preview over the terminal
        seconds(5)
        usage.begin(.terminal)   // a second terminal on screen: same feature, same session
        seconds(5)
        usage.end(.terminal)
        seconds(5)               // one terminal is still up
        usage.end(.files)
        usage.end(.terminal)
        usage.flush()

        let record = try #require(sink.records.first)
        #expect(record.number("terminal_s") == 25)
        #expect(record.number("terminal_sessions") == 1)
        #expect(record.number("files_s") == 15)
        #expect(record.number("files_sessions") == 1)
        #expect(record.number("foreground_s") == 25)
    }

    @Test func leavingAndComingBackIsASecondSession() throws {
        usage.begin(.chat)
        seconds(3)
        usage.end(.chat)
        seconds(2)
        usage.begin(.chat)
        seconds(3)
        usage.end(.chat)
        usage.flush()
        let record = try #require(sink.records.first)
        #expect(record.number("chat_sessions") == 2)
        #expect(record.number("chat_s") == 6)
    }

    @Test func anEndWithoutABeginIsIgnored() {
        usage.end(.voice)
        usage.begin(.voice)
        seconds(2)
        usage.end(.voice)
        usage.end(.voice)
        usage.flush()
        #expect(sink.records.first?.number("voice_s") == 2)
        #expect(sink.records.first?.number("voice_sessions") == 1)
    }

    @Test func backgroundTimeIsNotUsageAndTheBackgroundEntryFlushes() throws {
        usage.begin(.browser)
        seconds(20)
        clock.enterBackground()
        let first = try #require(sink.take().first)
        #expect(first.number("browser_s") == 20)
        #expect(first.number("foreground_s") == 20)

        // An hour away with the page still on screen, then ten seconds back in front.
        seconds(3_600)
        clock.enterForeground()
        seconds(10)
        usage.end(.browser)
        usage.flush()
        let second = try #require(sink.records.first)
        #expect(second.number("browser_s") == 10)
        #expect(second.number("foreground_s") == 10)
        // The page was still up when the app came back: that is a new session, in this window.
        #expect(second.number("browser_sessions") == 1)
    }

    @Test func aWindowClosesAfterFifteenMinutesOfForegroundTime() throws {
        usage.begin(.gui)
        seconds(14 * 60)
        usage.begin(.files)
        #expect(sink.records.isEmpty)
        seconds(61)
        usage.end(.files)
        let first = try #require(sink.take().first)
        #expect(first.number("gui_s") == 901.0)
        #expect(first.number("files_s") == 61)
        // gui is still up and accrues into the next window.
        seconds(30)
        usage.flush()
        let second = try #require(sink.records.first)
        #expect(second.number("gui_s") == 30)
        #expect(second.number("gui_sessions") == 0)
    }

    @Test func aWindowWithNoForegroundTimeAndNoSessionSendsNothing() {
        usage.flush()
        seconds(0.4)
        usage.flush()
        clock.enterBackground()
        clock.enterForeground()
        clock.enterBackground()
        #expect(sink.records.isEmpty)
    }

    @Test func foregroundTimeAloneIsReported() throws {
        seconds(42)
        usage.flush()
        let record = try #require(sink.records.first)
        #expect(record.number("foreground_s") == 42)
        #expect(record.fields.count == 1)
    }

    @Test func aSlotShowsOneFeatureAtATimeAndEndsItWhenReleased() throws {
        var slot: FeatureUsage.Slot? = FeatureUsage.Slot(usage)
        slot?.show(.terminal)
        seconds(5)
        slot?.show(.terminal)   // no change
        slot?.show(.chat)
        seconds(7)
        slot = nil              // the screen went away
        seconds(3)
        usage.flush()
        let record = try #require(sink.records.first)
        #expect(record.number("terminal_s") == 5)
        #expect(record.number("terminal_sessions") == 1)
        #expect(record.number("chat_s") == 7)
        #expect(record.number("chat_sessions") == 1)
        #expect(record.number("foreground_s") == 15)
    }

    @Test func everyEmittedKeyIsInTheCatalog() throws {
        let catalog = try Catalog.load("usage_window")
        for feature in FeatureUsage.Feature.allCases {
            usage.begin(feature)
            seconds(2)
            usage.end(feature)
        }
        usage.flush()
        let record = try #require(sink.records.first)
        #expect(catalog.violations(record).isEmpty, "\(catalog.violations(record))")
        #expect(record.fields.count == 1 + 2 * FeatureUsage.Feature.allCases.count)
    }
}
