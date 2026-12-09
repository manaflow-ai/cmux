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

    /// The CLI's and MCP's `openBrowser` opens a script's tab in the background: its page mounted (and claimed, unmarked)
    /// before the opener's `then` marked its surface, so it was never `opened` and never discarded (cmux#76601).
    @Test func aMarkAfterThePageMountedStillOpensTheTab() {
        var marks = TabAgentMarks()
        let surface = SurfaceID(rawValue: 6)
        marks.claim(surface: surface, key: "tab-late", pane: nil, machine: "", hasPage: false)
        #expect(!marks.opened.contains("tab-late"))
        marks.mark(surface: surface, session: "sess-late")
        #expect(marks.opened.contains("tab-late"))
        #expect(!marks.surfaces.contains(surface))
        // Claimed again (the tab mounts once more): still the agent's, and the mark is not left waiting.
        marks.claim(surface: surface, key: "tab-late", pane: nil, machine: "", hasPage: true)
        #expect(marks.opened.contains("tab-late"))
    }

    @Test func anotherSurfacesMarkNeverOpensThePersonsTab() {
        var marks = TabAgentMarks()
        marks.claim(surface: SurfaceID(rawValue: 7), key: "tab-person", pane: nil, machine: "", hasPage: false,
                    createdBy: WorkspaceCreator(kind: .person))
        marks.mark(surface: SurfaceID(rawValue: 8), session: nil)
        #expect(marks.opened.isEmpty)
        #expect(marks.surfaces == [SurfaceID(rawValue: 8)])
    }

    @Test func aClosedTabsSurfaceIsNotOpenedByALateMark() {
        var marks = TabAgentMarks()
        let surface = SurfaceID(rawValue: 9)
        marks.claim(surface: surface, key: "tab-gone", pane: nil, machine: "", hasPage: false)
        marks.forget("tab-gone")
        marks.mark(surface: surface, session: nil)
        #expect(marks.opened.isEmpty)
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
