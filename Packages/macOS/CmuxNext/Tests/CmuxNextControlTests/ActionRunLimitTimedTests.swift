import CmuxNextActions
@testable import CmuxNextControl
import CmuxNextSettings
import Testing

/// `cmux vm exec dev --timeout-ms 60000 -- CMD` (`cloud exec` with `timeoutMs`): `action.run` waits for the command's
/// own limit plus slack. Before, `cloud exec` took no timeout and every run ended at the 40 s result deadline, so a
/// longer command could not run through the app.
@MainActor
@Suite struct ActionRunLimitTimedTests {
    /// The catalog's `cloudExec`, as the control router lists it.
    static func cloudExec() throws -> ControlActionInfo {
        let descriptor = try #require(ActionCatalog.all.first { $0.id == "cloudExec" })
        var info = ControlActionInfo(id: "cloudExec", title: "Run Command on Cloud Machine…", category: "cloud", categoryTitle: "Cloud",
                                     cliName: "cloud exec", symbol: "terminal.fill", keywords: [], shortcut: nil, shortcutConfig: nil,
                                     arguments: descriptor.arguments.map(RegistryControlBridge.argumentInfo), targets: ["machine"],
                                     requiresMask: 0, requires: [], isBound: true, isDebugOnly: false, mainMenu: nil)
        info.waitsForResult = descriptor.waitsForResult
        return info
    }

    @Test func theCatalogsCloudExecTakesABoundedTimeout() throws {
        let timeout = try #require(try Self.cloudExec().arguments.first { $0.name == "timeoutMs" })
        #expect(timeout.kind == .int && timeout.isRequired == false && timeout.range == 1...300_000)
    }

    @Test func aLongTimeoutLengthensTheRunAndAShortOneDoesNot() throws {
        let exec = try Self.cloudExec()
        let limit = { (args: CmuxNextSettings.JSONValue?) in ActionRunLimit.limit(for: exec, wait: true, args: args) }
        // The CLI sends the value as typed; an agent's MCP call sends a number.
        #expect(limit(.object(["timeoutMs": .string("60000")])) == .seconds(70))
        #expect(limit(.object(["timeoutMs": .number(120_000)])) == .seconds(130))
        #expect(limit(.object(["timeoutMs": .string("1000")])) == ActionDescriptor.resultDeadline)
        #expect(limit(nil) == ActionDescriptor.resultDeadline)
        // Above the catalog's bound the router refuses the run; the limit never grows past it.
        #expect(limit(.object(["timeoutMs": .number(900_000)])) == .seconds(310))
        // Not a whole number of milliseconds: the usual deadline (the router refuses it too).
        #expect(limit(.object(["timeoutMs": .string("soon")])) == ActionDescriptor.resultDeadline)
        // Any spelling the router takes, and its text trimmed as the router trims it.
        #expect(limit(.object(["timeout_ms": .string(" 60000 ")])) == .seconds(70))
        #expect(limit(.object(["timeout-ms": .number(60_000)])) == .seconds(70))
    }

    @Test func anActionWithoutATimeoutArgumentKeepsTheResultDeadline() throws {
        var other = try Self.cloudExec()
        other.arguments = other.arguments.filter { $0.name != "timeoutMs" }
        #expect(ActionRunLimit.limit(for: other, wait: true, args: .object(["timeoutMs": .number(60_000)])) == ActionDescriptor.resultDeadline)
    }

    /// An `action.batch` op's own `timeoutMs` lengthens the batch's limit (review of the change).
    @Test func aBatchOpsTimeoutReachesTheBatchLimit() throws {
        let catalog = ControlCatalog(actions: [try Self.cloudExec()], debugActionsAvailable: false)
        let op: JSONValue = .object(["action": .string("cloudExec"), "args": .object(["command": .string("make"), "timeoutMs": .number(90_000)])])
        let ops = ControlRouter.batchActionsWithArgs(["ops": .array([op])], in: catalog)
        let limits = ops.compactMap { ActionRunLimit.limit(for: $0.action, wait: true, args: $0.args) }
        #expect(limits == [.seconds(100)])
    }
}
