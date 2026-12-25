import Foundation

extension AcpmuxEnvironment {
    /// One harness operation over a proved-person connection (`AcpmuxPersonLine`), returning the
    /// decoded result object directly without re-encoding on the main actor.
    @MainActor
    func personHarnessResult(_ method: AcpmuxHarnessMethod, params: [String: any Sendable]) async throws -> [String: Any] {
        let opened = await AcpmuxPersonLine.connectEnrolling(self, deadline: method.deadline)
        let line: AcpmuxPersonLine
        switch opened {
        case .success(let connected): line = connected
        case .failure(let failure):
            let detail: String = switch failure {
            case .noSocket(let path): "nothing answers on \(path)"
            case .refused(let why): why
            case .noAnswer: "the daemon did not answer in time"
            case .olderDaemon(let path): "the daemon at \(path) predates the person challenge"
            }
            throw AcpmuxRPCError(name: AcpmuxRPCError.unreachable, message: detail)
        }
        defer { line.close() }
        guard line.isPerson else {
            throw AcpmuxRPCError(
                code: -32000,
                name: "permission.person_required",
                message: line.notPersonReason?.description ?? "this app could not prove the person to acpmux"
            )
        }
        guard let result = await line.call(method.rawValue, params) else {
            if let error = line.lastError {
                throw AcpmuxRPCError(code: line.lastErrorCode, name: line.lastErrorReason, message: error)
            }
            throw AcpmuxRPCError(name: AcpmuxRPCError.unreachable, message: "the daemon did not answer in time")
        }
        return result
    }

    @MainActor
    private func personHarnessBox(_ method: AcpmuxHarnessMethod, params: [String: any Sendable]) async throws -> ResultBox {
        ResultBox(try await personHarnessResult(method, params: params))
    }

    /// One harness operation over a proved-person connection, encoded off the main actor.
    @concurrent nonisolated func personHarness(_ method: AcpmuxHarnessMethod, params: [String: any Sendable]) async throws -> Data {
        let box = try await personHarnessBox(method, params: params)
        return try JSONSerialization.data(withJSONObject: box.value)
    }
}
