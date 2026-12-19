import CmuxNextCollab
import Foundation
import Testing

/// Independent synthetic contract-shape test suite (`Fixtures/collab-contract-fixtures.json`),
/// mirroring Astra's 8-scenario sanitized contract fixture schema (`execution: "not-run"`, containing
/// `<timestamp>` and `<event-id>` placeholders).
///
/// Explicitly labeled synthetic — NOT a live router capture. Actual executed router verification
/// lives in the separate `CmuxNextCollabLiveRouterTests` target with zero synthetic fallback.
@MainActor
struct CollabContractFixturesTests {
    enum FixtureError: Error, Equatable {
        case missingFixtureFile(String)
        case emptyFixtureFile
        case malformedFixtureJSON(String)
        case missingRequiredScenarios([String])
        case invalidLiveProvenance(String)
    }

    struct DecodeCounts: Equatable {
        var scenarios: Int = 0
        var workspacesLists: Int = 0
        var shares: Int = 0
        var revokes: Int = 0
        var events: Int = 0
        var eventPages: Int = 0
        var wsFrames: Int = 0
        var serverErrors: Int = 0
        var decodedScenarioIDs: [String] = []
    }

    static let requiredScenarioIDs: Set<String> = [
        "disabled_before_auth",
        "first_share_eligible_remote",
        "roles_and_member_epochs",
        "ordered_http_events_and_ws_delivery",
        "reconnect_backfill",
        "idempotent_retry",
        "live_revocation_and_regrant",
        "unauthorized_third_and_local_private",
    ]

    @Test func decodeSyntheticEightScenarioContractFixturesAndRecordCounts() throws {
        let fixtureURL = try resolveBundledSyntheticFixtureURL()
        let data = try Data(contentsOf: fixtureURL)
        let counts = try Self.verifyAstraSchemaBundle(data, requireExecutedRouterProvenance: false, codec: CollabWireCodec())

        #expect(counts.scenarios == 8)
        #expect(counts.workspacesLists == 3)
        #expect(counts.shares == 2)
        #expect(counts.revokes == 1)
        #expect(counts.events == 2)
        #expect(counts.eventPages == 1)
        #expect(counts.wsFrames == 2)
        #expect(counts.serverErrors == 4)
        #expect(Set(counts.decodedScenarioIDs) == Self.requiredScenarioIDs)

        print(
            "SYNTHETIC_CONTRACT_FIXTURES_DECODE_SUMMARY source=\(fixtureURL.lastPathComponent) " +
            "execution=not-run scenarios=\(counts.scenarios) workspacesLists=\(counts.workspacesLists) " +
            "shares=\(counts.shares) revokes=\(counts.revokes) events=\(counts.events) " +
            "eventPages=\(counts.eventPages) wsFrames=\(counts.wsFrames) serverErrors=\(counts.serverErrors)"
        )
    }

    @Test func verifierFailsHardOnEmptyMalformedIncompleteAndNonExecutedProvenance() throws {
        let codec = CollabWireCodec()
        #expect(throws: FixtureError.emptyFixtureFile) {
            _ = try Self.verifyAstraSchemaBundle(Data(), requireExecutedRouterProvenance: false, codec: codec)
        }
        #expect(throws: FixtureError.self) {
            _ = try Self.verifyAstraSchemaBundle(Data("{bad".utf8), requireExecutedRouterProvenance: false, codec: codec)
        }
        #expect(throws: FixtureError.self) {
            _ = try Self.verifyAstraSchemaBundle(Data(#"{"scenarios":[]}"#.utf8), requireExecutedRouterProvenance: false, codec: codec)
        }

        // The bundled synthetic fixture (execution: "not-run" + <timestamp>) MUST be rejected when
        // live executed router provenance is required.
        let syntheticData = try Data(contentsOf: try resolveBundledSyntheticFixtureURL())
        #expect(throws: FixtureError.self) {
            _ = try Self.verifyAstraSchemaBundle(syntheticData, requireExecutedRouterProvenance: true, codec: codec)
        }
    }

    private func resolveBundledSyntheticFixtureURL() throws -> URL {
        if let bundled = Bundle.module.url(forResource: "collab-contract-fixtures", withExtension: "json", subdirectory: "Fixtures"),
           FileManager.default.fileExists(atPath: bundled.path) {
            return bundled
        }
        if let flat = Bundle.module.url(forResource: "collab-contract-fixtures", withExtension: "json"),
           FileManager.default.fileExists(atPath: flat.path) {
            return flat
        }
        throw FixtureError.missingFixtureFile("Fixtures/collab-contract-fixtures.json")
    }

    static func verifyAstraSchemaBundle(
        _ data: Data,
        requireExecutedRouterProvenance: Bool,
        codec: CollabWireCodec
    ) throws -> DecodeCounts {
        guard !data.isEmpty else { throw FixtureError.emptyFixtureFile }
        let rootObj: [String: Any]
        do {
            guard let parsed = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw FixtureError.malformedFixtureJSON("Top-level JSON must be an object.")
            }
            rootObj = parsed
        } catch let err as FixtureError {
            throw err
        } catch {
            throw FixtureError.malformedFixtureJSON(error.localizedDescription)
        }

        if requireExecutedRouterProvenance {
            try validateExecutedRouterProvenance(root: rootObj, rawText: String(decoding: data, as: UTF8.self))
        }

        guard let scenarios = rootObj["scenarios"] as? [[String: Any]], !scenarios.isEmpty else {
            throw FixtureError.malformedFixtureJSON("Expected non-empty 'scenarios' array.")
        }

        var counts = DecodeCounts()
        var seen = Set<String>()

        for scenario in scenarios {
            guard let id = scenario["id"] as? String, !id.isEmpty else {
                throw FixtureError.malformedFixtureJSON("Scenario missing 'id'.")
            }
            seen.insert(id)
            counts.scenarios += 1
            counts.decodedScenarioIDs.append(id)

            switch id {
            case "disabled_before_auth":
                let (status, body) = try responseParts(scenario["response"])
                #expect(status == 404)
                let err = codec.decodeServerError(status: status, data: body)
                if case let .server(s, _, rawCode, _) = err {
                    #expect(s == 404)
                    #expect(rawCode == "route.not_found")
                } else {
                    Issue.record("Expected 404 server error for disabled_before_auth")
                }
                counts.serverErrors += 1

            case "first_share_eligible_remote":
                let (status, body) = try responseParts(scenario["response"])
                #expect(status == 201)
                let share = try codec.decodeShareRow(body)
                #expect(share.role == .editor && share.memberEpoch == 1 && share.isActive)
                counts.shares += 1

            case "roles_and_member_epochs":
                let (edStatus, edBody) = try responseParts(scenario["response"])
                #expect(edStatus == 200)
                let edList = try codec.decodeWorkspacesList(edBody)
                #expect(edList.count == 1 && edList[0].role == .editor && edList[0].memberEpoch == 1)
                try assertMissingFieldThrows(edBody, key: "role", codec: codec)
                try assertMissingFieldThrows(edBody, key: "member_epoch", codec: codec)
                counts.workspacesLists += 1

                let (vwStatus, vwBody) = try responseParts(scenario["viewer_response"])
                #expect(vwStatus == 200)
                let vwList = try codec.decodeWorkspacesList(vwBody)
                #expect(vwList.count == 1 && vwList[0].role == .viewer && vwList[0].memberEpoch == 1)
                try assertMissingFieldThrows(vwBody, key: "role", codec: codec)
                counts.workspacesLists += 1

                let (owStatus, owBody) = try responseParts(scenario["owner_assignment"])
                #expect(owStatus == 400)
                let owErr = codec.decodeServerError(status: owStatus, data: owBody)
                if case let .server(s, code, _, _) = owErr {
                    #expect(s == 400 && code == .invalidRequest)
                } else {
                    Issue.record("Expected 400 collab.invalid_request for owner assignment")
                }
                counts.serverErrors += 1

            case "ordered_http_events_and_ws_delivery":
                let (status, body) = try responseParts(scenario["response"])
                #expect(status == 201)
                let ev = try codec.decodeEventResponse(body)
                #expect(ev.seq == 1 && ev.messageText == "hello from A")
                counts.events += 1

                let wsData = try jsonData(scenario["ws_event"])
                let frame = try codec.decodeServerFrame(String(decoding: wsData, as: UTF8.self))
                if case let .event(wsEv) = frame {
                    #expect(wsEv.seq == 1 && wsEv.messageText == "hello from A")
                } else {
                    Issue.record("Expected event WS frame")
                }
                counts.wsFrames += 1

            case "reconnect_backfill":
                let (status, body) = try responseParts(scenario["response"])
                #expect(status == 200)
                let page = try codec.decodeEventsPage(body)
                #expect(page.events.count == 1 && page.events[0].seq == 3 && page.nextAfter == 3 && !page.hasMore)
                counts.eventPages += 1

            case "idempotent_retry":
                let (status, body) = try responseParts(scenario["response"])
                #expect(status == 200)
                let ev = try codec.decodeEventResponse(body)
                #expect(ev.seq == 1)
                counts.events += 1

                let (cStatus, cBody) = try responseParts(scenario["changed_body_response"])
                #expect(cStatus == 409)
                let conflict = codec.decodeServerError(status: cStatus, data: cBody)
                #expect(conflict.isIdempotencyConflict)
                counts.serverErrors += 1

            case "live_revocation_and_regrant":
                let (revStatus, revBody) = try responseParts(scenario["revoke_response"])
                #expect(revStatus == 200)
                let revoked = try codec.decodeRevokeResult(revBody)
                #expect(revoked.revoked && revoked.memberEpoch == 2)
                counts.revokes += 1

                let wsData = try jsonData(scenario["ws_frame"])
                let frame = try codec.decodeServerFrame(String(decoding: wsData, as: UTF8.self))
                #expect(frame == .revoked(reason: "membership_revoked", memberEpoch: 2))
                counts.wsFrames += 1

                let closeCode = (scenario["ws_close_code"] as? Int) ?? (scenario["ws_close_code"] as? NSNumber)?.intValue
                #expect(closeCode == 1008)

                let (regStatus, regBody) = try responseParts(scenario["regrant_response"])
                #expect(regStatus == 201)
                let regrant = try codec.decodeShareRow(regBody)
                #expect(regrant.role == .editor && regrant.memberEpoch == 3 && regrant.memberEpoch > revoked.memberEpoch)
                counts.shares += 1

            case "unauthorized_third_and_local_private":
                let third = try requireObject(scenario["third_user"], label: "third_user")
                let (lStatus, lBody) = try responseParts(third["list_response"])
                #expect(lStatus == 200)
                let thirdList = try codec.decodeWorkspacesList(lBody)
                #expect(thirdList.isEmpty)
                counts.workspacesLists += 1

                let (chStatus, chBody) = try responseParts(third["channels_response"])
                #expect(chStatus == 404)
                #expect(codec.decodeServerError(status: chStatus, data: chBody).isAccessDenied)
                counts.serverErrors += 1

                let local = try requireObject(scenario["local_workspace"], label: "local_workspace")
                let (locStatus, locBody) = try responseParts(local["share_response"])
                #expect(locStatus == 403)
                #expect(codec.decodeServerError(status: locStatus, data: locBody) == .localWorkspacePrivate)

            default:
                break
            }
        }

        let missing = Self.requiredScenarioIDs.subtracting(seen).sorted()
        if !missing.isEmpty { throw FixtureError.missingRequiredScenarios(missing) }
        return counts
    }

    private static func validateExecutedRouterProvenance(root: [String: Any], rawText: String) throws {
        guard let prov = root["provenance"] as? [String: Any] else {
            throw FixtureError.invalidLiveProvenance("Missing 'provenance' object.")
        }
        let execution = (prov["execution"] as? String)?.lowercased() ?? ""
        let capturedFlag = (prov["captured_from_router"] as? Bool) == true
        guard capturedFlag || (execution != "" && execution != "not-run" && execution != "pending") else {
            throw FixtureError.invalidLiveProvenance("Router execution was '\(execution.isEmpty ? "unset" : execution)' (must be executed, not 'not-run').")
        }
        if (prov["synthetic"] as? Bool) == true {
            throw FixtureError.invalidLiveProvenance("Synthetic fixture rejected.")
        }
        guard let commit = prov["commit"] as? String, !commit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw FixtureError.invalidLiveProvenance("provenance.commit is required.")
        }
        for placeholder in ["<timestamp>", "<event-id>", "<same-event-id>"] {
            if rawText.contains(placeholder) {
                throw FixtureError.invalidLiveProvenance("Placeholder '\(placeholder)' is forbidden in executed router-captured.json.")
            }
        }
    }

    private static func requireObject(_ value: Any?, label: String) throws -> [String: Any] {
        guard let obj = value as? [String: Any] else {
            throw FixtureError.malformedFixtureJSON("Expected object for '\(label)'.")
        }
        return obj
    }

    private static func responseParts(_ value: Any?) throws -> (Int, Data) {
        let obj = try requireObject(value, label: "response")
        guard let status = (obj["status"] as? Int) ?? (obj["status"] as? NSNumber)?.intValue else {
            throw FixtureError.malformedFixtureJSON("Missing response status.")
        }
        let bodyData = try jsonData(obj["body"])
        return (status, bodyData)
    }

    private static func jsonData(_ value: Any?) throws -> Data {
        guard let obj = value as? [String: Any] else {
            throw FixtureError.malformedFixtureJSON("Expected JSON object payload.")
        }
        return try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
    }

    private static func assertMissingFieldThrows(_ workspacesBody: Data, key: String, codec: CollabWireCodec) throws {
        guard let obj = try JSONSerialization.jsonObject(with: workspacesBody) as? [String: Any],
              var rows = obj["workspaces"] as? [[String: Any]], !rows.isEmpty else {
            throw FixtureError.malformedFixtureJSON("Expected non-empty workspaces array.")
        }
        rows[0].removeValue(forKey: key)
        let mutated = try JSONSerialization.data(withJSONObject: ["workspaces": rows], options: [.sortedKeys])
        #expect(throws: CollabError.self) {
            _ = try codec.decodeWorkspacesList(mutated)
        }
    }
}
