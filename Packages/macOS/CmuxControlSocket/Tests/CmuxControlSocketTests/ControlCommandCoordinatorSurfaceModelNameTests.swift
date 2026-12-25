import Foundation
import Testing
@testable import CmuxControlSocket

@MainActor
@Suite("Surface resume model name")
struct ControlCommandCoordinatorSurfaceModelNameTests {
    @Test("surface resume set accepts the hook-observed antigravity model name")
    func surfaceResumeSetAcceptsObservedModelName() throws {
        let context = FakeSurfaceControlCommandContext()
        context.resumeResolution = .setFailed
        let coordinator = ControlCommandCoordinator(context: context)

        _ = coordinator.handle(ControlRequest(
            id: .int(1),
            method: "surface.resume.set",
            params: [
                "command": .string("agy --conversation checkpoint"),
                "kind": .string("antigravity"),
                "source": .string("agent-hook"),
                "model_name": .string("Gemini 4 Neon"),
            ]
        ))

        let inputs = try #require(context.resumeSetInputs)
        #expect(inputs.modelName == "Gemini 4 Neon")
    }

    @Test("surface resume set omits the model name when the hook sent none")
    func surfaceResumeSetWithoutModelNameFailsOpen() throws {
        let context = FakeSurfaceControlCommandContext()
        context.resumeResolution = .setFailed
        let coordinator = ControlCommandCoordinator(context: context)

        _ = coordinator.handle(ControlRequest(
            id: .int(1),
            method: "surface.resume.set",
            params: [
                "command": .string("agy --conversation checkpoint"),
                "kind": .string("antigravity"),
                "source": .string("agent-hook"),
            ]
        ))

        let inputs = try #require(context.resumeSetInputs)
        #expect(inputs.modelName == nil)
    }

    @Test("surface resume get surfaces the binding and record model name")
    func surfaceResumeGetEmitsModelName() throws {
        let context = FakeSurfaceControlCommandContext()
        let binding = ControlSurfaceResumeBinding(
            name: nil,
            kind: "antigravity",
            command: "agy --conversation checkpoint",
            cwd: nil,
            checkpointID: "checkpoint",
            source: "agent-hook",
            environment: nil,
            launchCommand: nil,
            permissionMode: nil,
            autoResume: true,
            approvalPolicyRawValue: nil,
            approvalRecordID: nil,
            executionLocationRawValue: "local",
            remoteWorkspaceID: nil,
            remoteSurfaceID: nil,
            remotePTYSessionID: nil,
            updatedAt: 21,
            modelName: "Gemini 4 Neon"
        )
        context.resumeResolution = .result(ControlSurfaceResumeSnapshot(
            windowID: nil,
            workspaceID: UUID(),
            paneID: nil,
            surfaceID: UUID(),
            cleared: false,
            binding: binding,
            restoreRecord: ControlSurfaceRestoreRecord(
                modeRawValue: "resume-agent",
                kind: "antigravity",
                checkpointID: "checkpoint",
                source: "agent-hook",
                workingDirectory: nil,
                environment: [:],
                launchCommand: nil,
                preparedArguments: nil,
                preparedArgumentsWorkingDirectory: nil,
                permissionMode: nil,
                legacyCommand: nil,
                modelName: "Gemini 4 Neon"
            )
        ))
        let coordinator = ControlCommandCoordinator(context: context)

        let result = coordinator.handle(ControlRequest(
            id: .int(1),
            method: "surface.resume.get",
            params: [:]
        ))
        guard case .ok(.object(let payload)) = result,
              case .object(let resumeBinding)? = payload["resume_binding"],
              case .object(let record)? = payload["restore_record"] else {
            Issue.record("expected structured resume payload")
            return
        }

        #expect(resumeBinding["model_name"] == .string("Gemini 4 Neon"))
        #expect(record["model_name"] == .string("Gemini 4 Neon"))
    }
}
