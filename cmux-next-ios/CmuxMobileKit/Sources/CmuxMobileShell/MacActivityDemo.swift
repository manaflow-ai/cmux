#if DEBUG && os(iOS) && canImport(ActivityKit)
@preconcurrency import ActivityKit
import CmuxMobileSurfaces
import Foundation
import OSLog

private let log = Logger(subsystem: "dev.cmux.mobile", category: "live-activity")

/// DEBUG only (compiled out of Release): Live Activities from `MacActivityFixture`, with no
/// account, for captures of the Lock Screen and the Dynamic Island in a simulator.
///
/// - `CMUX_MOBILE_LIVE_ACTIVITY_DEMO=<fixture>` at launch: one activity ("Studio") in that state;
///   `all`: several Macs, each in another state.
/// - `cmux-dev://live-activity?fixture=<fixture>`: the first demo activity steps to it;
///   `all` starts the Macs again; `end` ends every activity; `stale` starts one that turns stale (the
///   offline look: the service and the app stopped updating it).
///
/// The activity controller leaves the activities alone while the demo runs.
@MainActor
public enum MacActivityDemo {
    static let environmentKey = "CMUX_MOBILE_LIVE_ACTIVITY_DEMO"

    /// The Macs of `all`, each with its state (the most urgent first, as the plan orders them).
    static let fleet: [(mac: MacActivityAttributes, fixture: MacActivityFixture)] = [
        (MacActivityFixture.attributes, .permission),
        (MacActivityAttributes(macID: "fixture-mac-2", macName: "MacBook Pro"), .question),
        (MacActivityAttributes(macID: "fixture-mac-3", macName: "Mac mini"), .workingMany),
        (MacActivityAttributes(macID: "fixture-mac-4", macName: "iMac"), .chiefTask),
    ]

    /// At launch: starts the demo the environment asks for.
    public static func startIfRequested(environment: [String: String] = ProcessInfo.processInfo.environment) {
        guard let name = environment[environmentKey], !name.isEmpty else { return }
        MacActivityController.shared.demoActive = true
        log.notice("live activity demo: \(name, privacy: .public)")
        Task { await run(name) }
    }

    /// A `cmux-dev://live-activity` link.
    static func step(_ name: String) {
        MacActivityController.shared.demoActive = true
        log.notice("live activity demo step: \(name, privacy: .public)")
        Task { await run(name) }
    }

    private static func run(_ name: String) async {
        let now = Date()
        let running = Activity<MacActivityAttributes>.activities
        switch name {
        case "end":
            for activity in running { await activity.end(nil, dismissalPolicy: .immediate) }
        case "stale":
            // A working Mac whose stale date passes in a few seconds: iOS then marks it stale (the
            // look of an activity nothing has updated, as when the phone and the service lost the Mac).
            for activity in running { await activity.end(nil, dismissalPolicy: .immediate) }
            do {
                _ = try Activity.request(attributes: MacActivityFixture.attributes,
                                         content: ActivityContent(state: MacActivityFixture.working.state(now: now),
                                                                  staleDate: now.addingTimeInterval(3)),
                                         pushType: nil)
            } catch {
                log.error("live activity demo: stale request failed: \(String(describing: error), privacy: .public)")
            }
        case "all":
            for activity in running { await activity.end(nil, dismissalPolicy: .immediate) }
            for (mac, fixture) in fleet { start(mac, fixture.state(now: now)) }
        default:
            guard let fixture = MacActivityFixture(rawValue: name) else {
                log.error("live activity demo: no fixture \(name, privacy: .public)")
                return
            }
            let state = fixture.state(now: now)
            if let first = running.first(where: { $0.activityState == .active || $0.activityState == .stale }) {
                await first.update(ActivityContent(state: state, staleDate: nil),
                                   alertConfiguration: state.phase == .needsYou
                                       ? AlertConfiguration(title: LocalizedStringResource(stringLiteral: first.attributes.macName),
                                                            body: LocalizedStringResource(stringLiteral: state.headline), sound: .default)
                                       : nil)
            } else {
                start(MacActivityFixture.attributes, state)
            }
        }
    }

    private static func start(_ attributes: MacActivityAttributes, _ state: MacActivityAttributes.ContentState) {
        do {
            _ = try Activity.request(attributes: attributes, content: ActivityContent(state: state, staleDate: nil), pushType: nil)
        } catch {
            log.error("live activity demo: request failed: \(String(describing: error), privacy: .public)")
        }
    }
}
#endif
