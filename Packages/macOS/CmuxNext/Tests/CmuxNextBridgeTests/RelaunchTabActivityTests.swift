@testable import CmuxNextBridge
import CmuxNextCompat
@testable import CmuxNextDaemon
import CmuxNextDesignTokens
import Foundation
import Testing

@MainActor
struct RelaunchTabActivityTests {
    @Test func nonWorkingCommandRunProgramAndProgressReportsDoNotBlockRelaunch() {
        let sources: [StatusReport.Source] = [.command, .run, .program, .terminalProgress]
        let nonBlockingStates: [StatusIndicatorState] = [.idle, .success, .error, .waiting]
        for source in sources {
            for state in nonBlockingStates {
                let report = StatusReport(id: "\(source.rawValue):\(state)", source: source, state: state)
                let activity = StatusMapping.relaunchTabActivity(from: [report])
                #expect(!activity.runningCommand, "source=\(source) state=\(state) must not block relaunch")
                #expect(!activity.busyAgent)
            }
        }
    }

    @Test func loadingAndWorkingCommandRunProgramAndProgressReportsBlockRelaunch() {
        let sources: [StatusReport.Source] = [.command, .run, .program, .terminalProgress]
        let blockingStates: [StatusIndicatorState] = [.busy, .paused(progress: 0.5), .working]
        for source in sources {
            for state in blockingStates {
                let report = StatusReport(id: "\(source.rawValue):\(state)", source: source, state: state)
                let activity = StatusMapping.relaunchTabActivity(from: [report])
                #expect(activity.runningCommand, "source=\(source) state=\(state) must block relaunch")
                #expect(!activity.busyAgent)
            }
        }
    }

    @Test func onlyWorkingAgentReportMarksBusyAgent() {
        let working = StatusReport(id: "agent:1", source: .agent, state: .working)
        #expect(StatusMapping.relaunchTabActivity(from: [working]) == RelaunchTabActivity(busyAgent: true, runningCommand: false))

        for state in [StatusIndicatorState.idle, .success, .error, .waiting, .busy] {
            let report = StatusReport(id: "agent:\(state)", source: .agent, state: state)
            #expect(StatusMapping.relaunchTabActivity(from: [report]) == RelaunchTabActivity(), "state=\(state) must not mark busyAgent")
        }
    }

    @Test func tabProgramStatusDoneAndErrorDoNotBlockRelaunchWhileWorkingDoes() throws {
        let mapping = StatusMapping(turns: AgentTurnStateStore(), seen: ProgramStatusSeenStore())
        func tabWithProgramStatus(_ records: String) throws -> TabModel {
            let store = DaemonStore()
            let pane = PaneSnapshot(id: 1, tabs: [TabSnapshot(surface: 1, terminalResourceID: "term_1")])
            let screen = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [pane])
            store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "w", screens: [screen])]))
            let line = #"{"type":"stream_item","item":{"kind":"snapshot","snapshot":{"terminals":[{"id":"term_1","extra":{"program_status":\#(records)}}],"extra":{"state":{}}}}}"#
            let item = try #require(SessionStreamItem.decode(Data(line.utf8)))
            store.session.apply(item, in: store)
            return try #require(store.workspaces.first?.screens.first?.panes.first?.tabs.first)
        }

        let doneTab = try tabWithProgramStatus(#"[{"id":"","state":"done","app":"cargo","updated_seq":"1"}]"#)
        #expect(!mapping.relaunchTabActivity(doneTab).runningCommand)

        let errorTab = try tabWithProgramStatus(#"[{"id":"","state":"error","app":"cargo","updated_seq":"2"}]"#)
        #expect(!mapping.relaunchTabActivity(errorTab).runningCommand)

        let blockedTab = try tabWithProgramStatus(#"[{"id":"","state":"blocked","app":"cargo","updated_seq":"3"}]"#)
        #expect(!mapping.relaunchTabActivity(blockedTab).runningCommand)

        let workingTab = try tabWithProgramStatus(#"[{"id":"","state":"working","app":"cargo","updated_seq":"4"}]"#)
        #expect(mapping.relaunchTabActivity(workingTab).runningCommand)
    }
}
