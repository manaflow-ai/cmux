import CmuxNextDaemon
import Foundation

/// Resolves an `action.run` target given as a public id, or any unique
/// prefix of one, to the model id the action handlers use
/// (plans/cmux-next/state-ownership.md 4.3). The CLI knows public ids
/// (`win_…`, `ws_…`, `screen_…`, `pane_…`, `tab_…`, `term_…`, `grp_…`,
/// `tgrp_…`); a workspace's model id is its durable key and a window's its
/// UUID, so those need this mapping. Model ids still resolve.
///
/// Once the topology is loaded, an id that matches nothing is `not_found`
/// and a prefix that matches several objects is `ambiguous`; no handler
/// sees either. Kinds the topology does not list (column, screen group,
/// machine, room) pass through for their handler to check.
enum PublicIDTargetResolver {
    static func resolve(_ ref: ControlTargetRef, in topology: ControlTopology) throws -> ControlTargetRef {
        guard topology.isLoaded else { return ref }
        let kind = ControlRouter.normalizedKind(ref.kind)
        switch exactResolution(for: kind, ref: ref, in: topology) {
        case .untracked:
            return ref
        case .resolved(let modelID):
            return ControlTargetRef(kind: ref.kind, id: modelID)
        case .ambiguous(let matches):
            throw ambiguous(ref, matches)
        case .none:
            break
        }
        // A workspace group also answers to its exact name (`cmux workspace group create --parent Fleet`), never a prefix of it.
        if kind == "workspacegroup" {
            var named: [ControlWorkspaceGroupInfo] = []
            for group in topology.workspaceGroups where group.name == ref.id {
                named.append(group)
            }
            if named.count > 1 { throw ambiguous(ref, named.map { Candidate(modelID: $0.id, names: [$0.id]) }) }
            if let group = named.first { return ControlTargetRef(kind: ref.kind, id: group.id) }
        }
        guard let candidates = self.candidates(for: kind, in: topology) else { return ref }
        var seen = Set<String>()
        var prefixed: [Candidate] = []
        for candidate in candidates where candidate.names.contains(where: { $0.hasPrefix(ref.id) }) {
            let key = (candidate.sessionID ?? "") + "/" + candidate.modelID
            if seen.insert(key).inserted {
                prefixed.append(candidate)
            }
        }
        switch prefixed.count {
        case 0:
            throw notFound(ref)
        case 1:
            return ControlTargetRef(kind: ref.kind, id: prefixed[0].modelID)
        default:
            throw ambiguous(ref, prefixed)
        }
    }

    private enum ExactResult {
        case untracked
        case resolved(String)
        case ambiguous([Candidate])
        case none
    }

    private static func exactResolution(for kind: String, ref: ControlTargetRef, in topology: ControlTopology) -> ExactResult {
        let id = ref.id
        switch kind {
        case "workspace":
            var firstID: String?
            var firstSession: String?
            for workspace in topology.workspaces where workspace.id == id || workspace.publicID == id {
                if firstID == nil {
                    firstID = workspace.id
                    firstSession = workspace.sessionID
                } else if workspace.sessionID != firstSession {
                    var matches: [Candidate] = []
                    for prior in topology.workspaces where prior.id == id || prior.publicID == id {
                        matches.append(Candidate(modelID: prior.id, names: [prior.publicID, prior.id], sessionID: prior.sessionID))
                    }
                    return .ambiguous(matches)
                }
            }
            if let firstID { return .resolved(firstID) }
            return .none
        case "screen":
            for workspace in topology.workspaces {
                for screen in workspace.screens where screen.id == id {
                    return .resolved(screen.id)
                }
            }
            return .none
        case "pane":
            for workspace in topology.workspaces {
                for screen in workspace.screens {
                    for pane in screen.panes where pane.id == id {
                        return .resolved(pane.id)
                    }
                }
            }
            return .none
        case "tab", "surface", "terminal":
            for workspace in topology.workspaces {
                for screen in workspace.screens {
                    for pane in screen.panes {
                        for tab in pane.tabs where tab.id == id || tab.terminalResourceID == id || tab.terminalID == id {
                            return .resolved(tab.id)
                        }
                    }
                }
            }
            return .none
        case "window":
            let checkPublic = id.hasPrefix(ControlWindowInfo.publicPrefix)
            for window in topology.windows where window.id == id || (checkPublic && window.publicID == id) {
                return .resolved(window.id)
            }
            return .none
        case "workspacegroup":
            for group in topology.workspaceGroups where group.id == id {
                return .resolved(group.id)
            }
            return .none
        case "tabgroup":
            for workspace in topology.workspaces {
                for screen in workspace.screens {
                    for pane in screen.panes {
                        for group in pane.tabGroups where group.id == id {
                            return .resolved(group.id)
                        }
                    }
                }
            }
            return .none
        default:
            return .untracked
        }
    }

    private static func ambiguous(_ ref: ControlTargetRef, _ matches: [Candidate]) -> ControlError {
        ControlError(
            code: "ambiguous",
            message: ControlStrings.format("control.error.targetAmbiguous", "More than one %1$@ starts with %2$@", ref.kind, ref.id),
            data: ["candidates": .array(matches.map { .string($0.names.first ?? $0.modelID) })]
        )
    }

    static func notFound(_ ref: ControlTargetRef) -> ControlError {
        ControlError(code: "not_found", message: ControlStrings.format("control.error.targetNotFound", "No %1$@ matches %2$@", ref.kind, ref.id),
                     data: ["kind": .string(ref.kind), "id": .string(ref.id)])
    }

    /// The public id of the object a resolved (model id) target names.
    static func publicID(of ref: ControlTargetRef, in topology: ControlTopology) -> String {
        let id = ref.id
        switch ControlRouter.normalizedKind(ref.kind) {
        case "workspace":
            return topology.workspace(exactID: id)?.publicID ?? id
        case "window":
            return topology.windows.first(where: { $0.id == id })?.publicID ?? id
        case "screen", "pane", "tab", "surface", "terminal", "workspacegroup", "tabgroup":
            return id
        default:
            return id
        }
    }

    struct Candidate {
        var modelID: String
        /// Every id the object answers to, the public one first.
        var names: [String]
        /// The workspace's session (`ControlWorkspaceInfo.sessionID`); nil
        /// for the home session and for kinds that do not carry one.
        var sessionID: String? = nil
    }

    /// Nil for a kind the topology does not list.
    static func candidates(for kind: String, in topology: ControlTopology) -> [Candidate]? {
        switch kind {
        case "workspace":
            return topology.workspaces.map { Candidate(modelID: $0.id, names: [$0.publicID, $0.id], sessionID: $0.sessionID) }
        case "screen":
            var result: [Candidate] = []
            for workspace in topology.workspaces {
                for screen in workspace.screens {
                    result.append(Candidate(modelID: screen.id, names: [screen.id]))
                }
            }
            return result
        case "pane":
            var result: [Candidate] = []
            for workspace in topology.workspaces {
                for screen in workspace.screens {
                    for pane in screen.panes {
                        result.append(Candidate(modelID: pane.id, names: [pane.id]))
                    }
                }
            }
            return result
        case "tab", "surface", "terminal":
            var result: [Candidate] = []
            for workspace in topology.workspaces {
                for screen in workspace.screens {
                    for pane in screen.panes {
                        for tab in pane.tabs {
                            var names: [String] = [tab.id]
                            if let res = tab.terminalResourceID { names.append(res) }
                            if let term = tab.terminalID { names.append(term) }
                            result.append(Candidate(modelID: tab.id, names: names))
                        }
                    }
                }
            }
            return result
        case "window":
            return topology.windows.map { Candidate(modelID: $0.id, names: [$0.publicID, $0.id]) }
        case "workspacegroup":
            return topology.workspaceGroups.map { Candidate(modelID: $0.id, names: [$0.id]) }
        case "tabgroup":
            var result: [Candidate] = []
            for workspace in topology.workspaces {
                for screen in workspace.screens {
                    for pane in screen.panes {
                        for group in pane.tabGroups {
                            result.append(Candidate(modelID: group.id, names: [group.id]))
                        }
                    }
                }
            }
            return result
        default:
            return nil
        }
    }

    /// The public id of an object a daemon command created, once the
    /// topology has applied its echo; nil when it is gone again.
    static func publicID(of object: DaemonCreatedObject, in topology: ControlTopology) -> String? {
        switch object.kind {
        case .workspace:
            return topology.workspace(exactID: object.id)?.publicID
        case .screen:
            return topology.screen(handle: object.id)?.id
        case .pane:
            return topology.pane(handle: object.id)?.id
        case .tab:
            return topology.tab(surface: object.id)?.id
        case .terminal:
            let tab = topology.tab(terminalID: object.id)
            return tab?.terminalResourceID ?? tab?.terminalID
        case .tabGroup, .workspaceGroup:
            return object.id
        }
    }
}
