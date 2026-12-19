import CmuxNextCollab
import Foundation
import Testing

/// Dedicated live router-capture check (`CmuxNextCollabLiveRouterTests`), strictly separate from
/// independent unit and synthetic contract tests (`CmuxNextCollabTests`).
///
/// Requires an **executed** `router-captured.json` produced by Astra's `/v1/collab` router, supplied
/// explicitly via `CMUX_COLLAB_ROUTER_CAPTURED_PATH`, with verified non-synthetic provenance:
/// - `provenance.execution` must not be `"not-run"` or `"pending"` (or `captured_from_router == true`)
/// - `provenance.commit` must be non-empty
/// - ZERO synthetic placeholders (`<timestamp>`, `<event-id>`, `<same-event-id>`)
///
/// **Zero fallback:** unset, missing, empty, malformed, non-executed, or incomplete files fail hard.
@MainActor
struct CollabLiveRouterCaptureTests {
    enum CaptureError: Error, Equatable {
        case missingPath(String)
        case emptyFile
        case malformedJSON(String)
        case unexecutedOrSyntheticProvenance(String)
        case missingRequiredScenarios([String])
    }

    static let requiredScenarios: Set<String> = [
        "disabled_before_auth",
        "first_share_eligible_remote",
        "roles_and_member_epochs",
        "ordered_http_events_and_ws_delivery",
        "reconnect_backfill",
        "idempotent_retry",
        "live_revocation_and_regrant",
        "unauthorized_third_and_local_private",
    ]

    @Test func decodeExecutedAstraRouterCapturedJSONWithProvenanceNoFallback() throws {
        let rawPath = ProcessInfo.processInfo.environment["CMUX_COLLAB_ROUTER_CAPTURED_PATH"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !rawPath.isEmpty else {
            throw CaptureError.missingPath(
                "CMUX_COLLAB_ROUTER_CAPTURED_PATH is unset; actual executed router-captured.json from Astra is required (zero synthetic fallback)."
            )
        }
        let fileURL = URL(fileURLWithPath: rawPath)
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw CaptureError.missingPath("router-captured.json not found at \(rawPath)")
        }
        let data = try Data(contentsOf: fileURL)
        guard !data.isEmpty else { throw CaptureError.emptyFile }

        let rawText = String(decoding: data, as: UTF8.self)
        for placeholder in ["<timestamp>", "<event-id>", "<same-event-id>"] {
            if rawText.contains(placeholder) {
                throw CaptureError.unexecutedOrSyntheticProvenance("Found synthetic placeholder '\(placeholder)' in \(fileURL.lastPathComponent).")
            }
        }

        let rootObj: [String: Any]
        do {
            guard let parsed = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw CaptureError.malformedJSON("Top-level JSON must be an object.")
            }
            rootObj = parsed
        } catch let err as CaptureError {
            throw err
        } catch {
            throw CaptureError.malformedJSON(error.localizedDescription)
        }

        guard let prov = rootObj["provenance"] as? [String: Any] else {
            throw CaptureError.unexecutedOrSyntheticProvenance("Missing top-level 'provenance' object.")
        }
        let execution = (prov["execution"] as? String)?.lowercased() ?? ""
        let capturedFlag = (prov["captured_from_router"] as? Bool) == true
        guard capturedFlag || (!execution.isEmpty && execution != "not-run" && execution != "pending") else {
            throw CaptureError.unexecutedOrSyntheticProvenance(
                "router-captured.json provenance reports execution='\(execution.isEmpty ? "unset" : execution)' (live router was not executed)."
            )
        }
        guard let commit = prov["commit"] as? String, !commit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CaptureError.unexecutedOrSyntheticProvenance("provenance.commit is required.")
        }
        guard let scenarios = rootObj["scenarios"] as? [[String: Any]], !scenarios.isEmpty else {
            throw CaptureError.malformedJSON("Expected non-empty 'scenarios' array.")
        }

        let codec = CollabWireCodec()
        var decodedScenarios = 0, workspacesLists = 0, shares = 0, revokes = 0, events = 0, eventPages = 0, wsFrames = 0, serverErrors = 0
        var seen = Set<String>()

        for scenario in scenarios {
            guard let id = scenario["id"] as? String, !id.isEmpty else {
                throw CaptureError.malformedJSON("Scenario missing 'id'.")
            }
            seen.insert(id)
            decodedScenarios += 1

            switch id {
            case "disabled_before_auth":
                let (s, b) = try responseParts(scenario["response"])
                #expect(s == 404)
                _ = codec.decodeServerError(status: s, data: b)
                serverErrors += 1
            case "first_share_eligible_remote":
                let (s, b) = try responseParts(scenario["response"])
                #expect(s == 201)
                let share = try codec.decodeShareRow(b)
                #expect(share.role == .editor && share.memberEpoch == 1 && share.isActive && share.createdAt != nil)
                shares += 1
            case "roles_and_member_epochs":
                let (es, eb) = try responseParts(scenario["response"])
                #expect(es == 200)
                let edList = try codec.decodeWorkspacesList(eb)
                #expect(edList.count == 1 && edList[0].role == .editor && edList[0].memberEpoch == 1 && edList[0].createdAt != nil)
                try assertStrippedThrows(eb, key: "role", codec: codec)
                try assertStrippedThrows(eb, key: "member_epoch", codec: codec)
                workspacesLists += 1

                let (vs, vb) = try responseParts(scenario["viewer_response"])
                #expect(vs == 200)
                let vwList = try codec.decodeWorkspacesList(vb)
                #expect(vwList.count == 1 && vwList[0].role == .viewer && vwList[0].memberEpoch == 1 && vwList[0].createdAt != nil)
                workspacesLists += 1

                let (os, ob) = try responseParts(scenario["owner_assignment"])
                #expect(os == 400)
                _ = codec.decodeServerError(status: os, data: ob)
                serverErrors += 1
            case "ordered_http_events_and_ws_delivery":
                let (s, b) = try responseParts(scenario["response"])
                #expect(s == 201)
                let ev = try codec.decodeEventResponse(b)
                #expect(ev.seq == 1 && !ev.id.contains("<"))
                events += 1

                let wsData = try jsonData(scenario["ws_event"])
                let frame = try codec.decodeServerFrame(String(decoding: wsData, as: UTF8.self))
                guard case let .event(wsEv) = frame else { throw CaptureError.malformedJSON("Expected WS event frame.") }
                #expect(wsEv.seq == 1 && !wsEv.id.contains("<"))
                wsFrames += 1
            case "reconnect_backfill":
                let (s, b) = try responseParts(scenario["response"])
                #expect(s == 200)
                let page = try codec.decodeEventsPage(b)
                #expect(!page.events.isEmpty && page.nextAfter >= page.events[0].seq)
                eventPages += 1
            case "idempotent_retry":
                let (s, b) = try responseParts(scenario["response"])
                #expect(s == 200)
                let ev = try codec.decodeEventResponse(b)
                #expect(ev.seq >= 1)
                events += 1

                let (cs, cb) = try responseParts(scenario["changed_body_response"])
                #expect(cs == 409)
                #expect(codec.decodeServerError(status: cs, data: cb).isIdempotencyConflict)
                serverErrors += 1
            case "live_revocation_and_regrant":
                let (rs, rb) = try responseParts(scenario["revoke_response"])
                #expect(rs == 200)
                let rev = try codec.decodeRevokeResult(rb)
                #expect(rev.revoked && rev.memberEpoch >= 2)
                revokes += 1

                let wsData = try jsonData(scenario["ws_frame"])
                let frame = try codec.decodeServerFrame(String(decoding: wsData, as: UTF8.self))
                guard case let .revoked(_, ep) = frame else { throw CaptureError.malformedJSON("Expected WS revoked frame.") }
                #expect(ep == rev.memberEpoch)
                wsFrames += 1

                let (gs, gb) = try responseParts(scenario["regrant_response"])
                #expect(gs == 201)
                let reg = try codec.decodeShareRow(gb)
                #expect(reg.memberEpoch > rev.memberEpoch && reg.createdAt != nil)
                shares += 1
            case "unauthorized_third_and_local_private":
                let third = try requireObject(scenario["third_user"], label: "third_user")
                let (ls, lb) = try responseParts(third["list_response"])
                let thirdWorkspaces = try codec.decodeWorkspacesList(lb)
                #expect(ls == 200 && thirdWorkspaces.isEmpty)
                workspacesLists += 1

                let (cs, cb) = try responseParts(third["channels_response"])
                #expect(cs == 404 && codec.decodeServerError(status: cs, data: cb).isAccessDenied)
                serverErrors += 1

                let local = try requireObject(scenario["local_workspace"], label: "local_workspace")
                let (los, lob) = try responseParts(local["share_response"])
                #expect(los == 403 && codec.decodeServerError(status: los, data: lob) == .localWorkspacePrivate)
            default:
                break
            }
        }

        let missing = Self.requiredScenarios.subtracting(seen).sorted()
        if !missing.isEmpty { throw CaptureError.missingRequiredScenarios(missing) }

        print(
            "LIVE_ROUTER_CAPTURE_DECODE_SUMMARY source=\(fileURL.lastPathComponent) " +
            "commit=\(commit) execution=\(execution) scenarios=\(decodedScenarios) " +
            "workspacesLists=\(workspacesLists) shares=\(shares) revokes=\(revokes) " +
            "events=\(events) eventPages=\(eventPages) wsFrames=\(wsFrames) serverErrors=\(serverErrors)"
        )
    }

    private func requireObject(_ value: Any?, label: String) throws -> [String: Any] {
        guard let obj = value as? [String: Any] else { throw CaptureError.malformedJSON("Expected object for '\(label)'.") }
        return obj
    }

    private func responseParts(_ value: Any?) throws -> (Int, Data) {
        let obj = try requireObject(value, label: "response")
        guard let status = (obj["status"] as? Int) ?? (obj["status"] as? NSNumber)?.intValue else {
            throw CaptureError.malformedJSON("Missing response status.")
        }
        return (status, try jsonData(obj["body"]))
    }

    private func jsonData(_ value: Any?) throws -> Data {
        guard let obj = value as? [String: Any] else { throw CaptureError.malformedJSON("Expected JSON object.") }
        return try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
    }

    private func assertStrippedThrows(_ workspacesBody: Data, key: String, codec: CollabWireCodec) throws {
        guard let obj = try JSONSerialization.jsonObject(with: workspacesBody) as? [String: Any],
              var rows = obj["workspaces"] as? [[String: Any]], !rows.isEmpty else {
            throw CaptureError.malformedJSON("Expected non-empty workspaces array.")
        }
        rows[0].removeValue(forKey: key)
        let mutated = try JSONSerialization.data(withJSONObject: ["workspaces": rows], options: [.sortedKeys])
        #expect(throws: CollabError.self) {
            _ = try codec.decodeWorkspacesList(mutated)
        }
    }
}
