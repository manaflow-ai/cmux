import CmuxNextDaemon
import CmuxNextDaemonService
import Testing

/// cmux#76601: `cmux tab create browser` runs wholly in the daemon, so no app path marked its tab the agent's and
/// `HibernationPlanner.agentPageMinutes` never discarded its idle page. The tab's `extra.created_by` now claims it:
/// an agent's or a script's tab is `opened` (and driven, with its session) when its page mounts; the person's never.
@Suite struct AgentCreatedTabMarksTests {
    @Test func anAgentsTabIsOpenedAndDrivenWithItsSession() {
        var marks = TabAgentMarks()
        let creator = WorkspaceCreator(kind: .agent, session: "sess-a")
        marks.claim(surface: SurfaceID(rawValue: 1), key: "tab-a", pane: nil, machine: "", hasPage: false, createdBy: creator)
        #expect(marks.opened.contains("tab-a"))
        #expect(marks.tabs.contains("tab-a"))
        #expect(marks.sessions["tab-a"] == "sess-a")
    }

    @Test func aScriptsTabIsOpenedWithNoSession() {
        var marks = TabAgentMarks()
        marks.claim(surface: SurfaceID(rawValue: 2), key: "tab-s", pane: nil, machine: "", hasPage: false,
                    createdBy: WorkspaceCreator(kind: .script))
        #expect(marks.opened.contains("tab-s"))
        #expect(marks.tabs.contains("tab-s"))
        #expect(marks.sessions["tab-s"] == nil)
    }

    @Test func aTabWhosePageAlreadyExistsIsOpenedButNotDriven() {
        var marks = TabAgentMarks()
        marks.claim(surface: SurfaceID(rawValue: 3), key: "tab-p", pane: nil, machine: "", hasPage: true,
                    createdBy: WorkspaceCreator(kind: .agent, session: "sess-b"))
        #expect(marks.opened.contains("tab-p"))
        #expect(!marks.tabs.contains("tab-p"))
        #expect(marks.sessions["tab-p"] == nil)
    }

    @Test func thePersonsTabsAreNeverMarked() {
        for creator in [WorkspaceCreator(kind: .person), WorkspaceCreator(kind: .other("robot")), nil] {
            var marks = TabAgentMarks()
            marks.claim(surface: SurfaceID(rawValue: 4), key: "tab-h", pane: nil, machine: "", hasPage: false, createdBy: creator)
            #expect(marks.opened.isEmpty, "\(String(describing: creator))")
            #expect(marks.tabs.isEmpty, "\(String(describing: creator))")
        }
    }

    @Test func anAgentOpenedSurfaceKeepsItsOwnSession() {
        var marks = TabAgentMarks()
        let surface = SurfaceID(rawValue: 5)
        marks.mark(surface: surface, session: "sess-app")
        marks.claim(surface: surface, key: "tab-o", pane: nil, machine: "", hasPage: false,
                    createdBy: WorkspaceCreator(kind: .agent, session: "sess-cli"))
        #expect(marks.sessions["tab-o"] == "sess-app")
        marks.forget("tab-o")
        #expect(!marks.opened.contains("tab-o"))
    }
}
