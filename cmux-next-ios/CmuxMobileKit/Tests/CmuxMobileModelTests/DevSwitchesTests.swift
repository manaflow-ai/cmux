import Foundation
import Testing
@testable import CmuxMobileModel

/// Developer switches: the `cmux-dev://switch` grammar, the catalog's shape, and what applying a
/// command stores (the Settings page, the link and scripts/switch.sh share `DevSwitches.apply`).
@Suite(.serialized) struct DevSwitchesTests {
    private func command(_ text: String) -> DevSwitchCommand? { URL(string: text).flatMap(DevSwitchCommand.init(url:)) }

    private func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
        let suite = "cmuxMobile.tests.devswitch.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(defaults)
    }

    @Test func linkGrammar() {
        #expect(command("cmux-dev://switch?name=tabs.history&value=today") == .set(name: "tabs.history", value: "today"))
        #expect(command("cmux-dev://switch/?value=today&name=tabs.history") == .set(name: "tabs.history", value: "today"))
        #expect(command("CMUX-DEV://SWITCH?name=tabs.history&value=today") == .set(name: "tabs.history", value: "today"))
        #expect(command("cmux-dev://switch?name=tabs.history&reset=1") == .reset(name: "tabs.history"))
        #expect(command("cmux-dev://switch?reset=1") == .resetAll)
        // A lane's switch before its catalog entry lands still parses.
        #expect(command("cmux-dev://switch?name=lane.example&value=b") == .set(name: "lane.example", value: "b"))
    }

    @Test func linkGrammarRefusesEverythingElse() {
        for text in [
            "cmux://switch?name=tabs.history&value=today",           // another scheme
            "cmux-dev-tag://switch?name=tabs.history&value=today",
            "cmux-dev://workspace/ws_0?name=a&value=b",               // another host
            "cmux-dev://switch/extra?name=a&value=b",                 // a path
            "cmux-dev://switch",                                      // nothing to do
            "cmux-dev://switch?name=tabs.history",                    // no value
            "cmux-dev://switch?value=today",                          // no name
            "cmux-dev://switch?name=tabs.history&value=",             // empty value
            "cmux-dev://switch?name=tabs.history&value=a&reset=1",    // set and reset
            "cmux-dev://switch?reset=0",
            "cmux-dev://switch?reset=yes",
            "cmux-dev://switch?name=tabs.history&value=a&extra=1",    // unknown parameter
            "cmux-dev://switch?name=tabs.history&value=a&value=b",    // repeated parameter
            "cmux-dev://switch?name=.hidden&value=a",                 // name must start with a letter or digit
            "cmux-dev://switch?name=a%20b&value=a",
            "cmux-dev://switch?name=a&value=a%2Fb",
            "cmux-dev://switch?name=a&value=\(String(repeating: "x", count: 65))",
        ] {
            #expect(command(text) == nil, "\(text)")
        }
    }

    @Test func commandsRoundTripThroughTheirLink() {
        for command in [DevSwitchCommand.set(name: "tabs.history", value: "today"), .reset(name: "tabs.history"), .resetAll] {
            #expect(DevSwitchCommand(url: command.url) == command)
        }
        #expect(DevSwitchCommand.set(name: "tabs.history", value: "today").url.absoluteString
                == "cmux-dev://switch?name=tabs.history&value=today")
    }

    @Test func catalogIsWellFormed() {
        #expect(!DevSwitches.all.isEmpty)
        #expect(Set(DevSwitches.all.map(\.name)).count == DevSwitches.all.count, "a name is listed twice")
        for entry in DevSwitches.all {
            #expect(DevSwitches.isValidName(entry.name), "\(entry.name)")
            #expect(entry.key == "devswitch.\(entry.name)")
            #expect(!entry.title.isEmpty)
            #expect(entry.options.count >= 2, "\(entry.name) has nothing to switch between")
            #expect(Set(entry.options.map(\.value)).count == entry.options.count, "\(entry.name) lists a value twice")
            #expect(entry.allows(entry.defaultValue), "\(entry.name)'s default is not one of its values")
            for option in entry.options { #expect(DevSwitches.isValidValue(option.value), "\(entry.name)=\(option.value)") }
        }
        let history = DevSwitches.named("tabs.history")
        #expect(history?.defaultValue == "dock")
        #expect(history?.options.map(\.value) == ["dock", "today", "split", "address", "hold"])
        #expect(DevSwitches.named("tabs.paneTabs") == nil)
        #expect(DevSwitches.named("tabs.liveNeighbors")?.options.map(\.value) == ["on", "off"])
        #expect(DevSwitches.named("tabs.liveNeighbors")?.defaultValue == "on")
        #expect(DevSwitches.named("tabs.newTabMenu")?.options.map(\.value) == ["on", "off"])
        #expect(DevSwitches.named("tabs.newTabMenu")?.defaultValue == "on")
        // The drawn-tabs lane (pane stacks) was dropped: the grid is the base's.
        #expect(DevSwitches.named("tabs.paneStacks") == nil)
    }

    @Test func applyStoresResetsAndRefuses() throws {
        try withDefaults { defaults in
            let history = try #require(DevSwitches.named("tabs.history"))
            #expect(history.current(in: defaults) == "dock")

            #expect(DevSwitches.apply(.set(name: "tabs.history", value: "today"), to: defaults) == .set(name: "tabs.history", value: "today"))
            #expect(defaults.string(forKey: "devswitch.tabs.history") == "today")
            #expect(history.current(in: defaults) == "today")

            // A catalog switch refuses a value it does not list and keeps its value.
            #expect(DevSwitches.apply(.set(name: "tabs.history", value: "nope"), to: defaults) == .refused(name: "tabs.history", value: "nope"))
            #expect(history.current(in: defaults) == "today")

            // An unknown stored value reads as the default.
            defaults.set("garbage", forKey: history.key)
            #expect(history.current(in: defaults) == "dock")

            // A name the catalog does not list takes any valid value and shows as uncataloged.
            DevSwitches.apply(.set(name: "lane.example", value: "b"), to: defaults)
            #expect(DevSwitches.uncataloged(in: defaults).map(\.name) == ["lane.example"])
            #expect(DevSwitches.uncataloged(in: defaults).map(\.value) == ["b"])

            #expect(DevSwitches.apply(.reset(name: "tabs.history"), to: defaults) == .reset(name: "tabs.history"))
            #expect(defaults.object(forKey: history.key) == nil)

            defaults.set("today", forKey: history.key)
            defaults.set(true, forKey: "cmuxMobile.setupComplete")
            #expect(DevSwitches.apply(.resetAll, to: defaults) == .resetAll(count: 2))
            #expect(DevSwitches.storedKeys(in: defaults).isEmpty)
            // Only switches go.
            #expect(defaults.bool(forKey: "cmuxMobile.setupComplete"))
        }
    }

    /// A launch argument's switch is stored and leaves the argument domain, so a later link or pick
    /// is not hidden behind it; other arguments stay. The pure half: no process-wide state.
    @Test func launchArgumentsSplitIntoSwitchesAndTheRest() {
        let split = DevSwitches.splitLaunchArguments([
            "devswitch.tabs.history": "today", "devswitch.bad": 3, "cmuxMobile.setupComplete": "YES", "AppleLanguages": ["en"],
        ])
        #expect(split.switches == ["devswitch.tabs.history": "today"])
        #expect(Set(split.remaining.keys) == ["cmuxMobile.setupComplete", "AppleLanguages"])
        #expect(DevSwitches.splitLaunchArguments(["AppleLanguages": ["en"]]).switches.isEmpty)
    }

    /// The legacy move alone: the argument-domain half is process-wide, so its logic is tested pure above.
    @Test func launchMovesTheOldTabHistoryKeyIntoItsSwitch() throws {
        try withDefaults { defaults in
            defaults.set("split", forKey: "tabs-history-style")
            DevSwitches.migrateLegacyKeys(defaults)
            #expect(defaults.string(forKey: "devswitch.tabs.history") == "split")
            #expect(defaults.object(forKey: "tabs-history-style") == nil)

            // A value already on the switch wins over the old key.
            defaults.set("hold", forKey: "tabs-history-style")
            DevSwitches.migrateLegacyKeys(defaults)
            #expect(defaults.string(forKey: "devswitch.tabs.history") == "split")
            #expect(defaults.object(forKey: "tabs-history-style") == nil)
        }
    }

    /// The spinner switches offer no Arc (Aziz, 2026-12-04: "too heavy"), and the button and
    /// reaching-a-Mac roles default to Spokes like every role but an agent at work (Dots). An `arc`
    /// an earlier build stored is refused by a set and reads as the role's default.
    @Test func spinnerSwitchesHaveNoArc() throws {
        let spinners = DevSwitches.all.filter { $0.name == "ui.spinner" || $0.name.hasPrefix("ui.spinner.") }
        #expect(spinners.map(\.name).sorted() == ["ui.spinner", "ui.spinner.button", "ui.spinner.connecting", "ui.spinner.inline",
                                                   "ui.spinner.page", "ui.spinner.thinking"])
        for spinner in spinners {
            #expect(!spinner.allows("arc"), "\(spinner.name) offers Arc")
            #expect(spinner.allows(spinner.defaultValue))
        }
        let defaults = Dictionary(uniqueKeysWithValues: spinners.map { ($0.name, $0.defaultValue) })
        #expect(defaults == ["ui.spinner": "auto", "ui.spinner.page": "spokes", "ui.spinner.inline": "spokes",
                             "ui.spinner.button": "spokes", "ui.spinner.thinking": "dots", "ui.spinner.connecting": "spokes"])
        try withDefaults { store in
            #expect(DevSwitches.apply(.set(name: "ui.spinner.button", value: "arc"), to: store)
                == .refused(name: "ui.spinner.button", value: "arc"))
            store.set("arc", forKey: "devswitch.ui.spinner.connecting")
            #expect(DevSwitch.uiSpinnerConnecting.current(in: store) == "spokes")
        }
    }
}
