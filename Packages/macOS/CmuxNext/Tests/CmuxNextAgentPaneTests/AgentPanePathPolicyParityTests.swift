import Foundation
import Testing
@testable import CmuxNextAgentPane

/// The folder rule (``AgentPanePathPolicy/checkNow(_:scope:)``) against the shared
/// cases (cmux-tui/crates/cmux-agent-pane-policy/tests/cases/path_policy.json)
/// that the Rust `path_check` op runs too, on a real disk: each case gets its
/// own temporary folder `$T` (a link into /private on a Mac, `$R` its realpath)
/// holding the corpus's folders, files and links. The log notes are the Rust
/// test's to compare; here the frame, the gesture roots used and the refusal.
struct AgentPanePathPolicyParityTests {
    nonisolated(unsafe) static let corpus: [String: Any] = {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { root.deleteLastPathComponent() }
        let file = root.appendingPathComponent("cmux-tui/crates/cmux-agent-pane-policy/tests/cases/path_policy.json")
        guard let data = try? Data(contentsOf: file),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return object
    }()

    struct Folder {
        var t: String
        var r: String

        func subst(_ text: String) -> String {
            text.replacingOccurrences(of: "$T", with: t).replacingOccurrences(of: "$R", with: r)
        }

        func subst(_ value: Any) -> Any {
            switch value {
            case let s as String: return subst(s)
            case let a as [Any]: return a.map { subst($0) }
            case let o as [String: Any]:
                var out: [String: Any] = [:]
                for (k, v) in o { out[subst(k)] = subst(v) }
                return out
            default: return value
            }
        }
    }

    static func makeFolder(_ fs: [String: Any], extra: [String]) throws -> Folder {
        let made = FileManager.default.temporaryDirectory.appendingPathComponent("pp-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: made, withIntermediateDirectories: true)
        let resolved = try #require(realpath(made, nil))
        let folder = Folder(t: made, r: String(cString: resolved))
        free(resolved)
        let manager = FileManager.default
        for dir in (fs["dirs"] as? [String] ?? []) + extra {
            try manager.createDirectory(atPath: folder.subst(dir), withIntermediateDirectories: true)
        }
        for file in fs["files"] as? [String] ?? [] {
            #expect(manager.createFile(atPath: folder.subst(file), contents: Data()))
        }
        for (from, to) in fs["links"] as? [String: String] ?? [:] {
            try manager.createSymbolicLink(atPath: folder.subst(from), withDestinationPath: folder.subst(to))
        }
        return folder
    }

    static func scope(_ raw: [String: Any], _ folder: Folder) -> AgentPanePathPolicy.Scope {
        let s = folder.subst(raw) as? [String: Any] ?? [:]
        var agentHome: AgentHomeFill?
        if let home = s["agent_home"] as? [String: Any], let base = home["base"] as? String,
           let workspace = home["workspace"] as? String {
            agentHome = AgentHomeFill(home: AgentHome(base: base), workspace: workspace)
        }
        return AgentPanePathPolicy.Scope(roots: s["roots"] as? [String] ?? [],
                                      gestureRoots: s["gesture_roots"] as? [String] ?? [],
                                      fillCwd: s["fill_cwd"] as? String,
                                      agentHome: agentHome,
                                      home: s["home"] as? String,
                                      granted: s["granted"] as? [String] ?? [],
                                      workspaceID: s["workspace_id"] as? String,
                                      inheritedCwds: s["inherited_cwds"] as? [String] ?? [])
    }

    @Test func checksMatchTheSharedCases() throws {
        let cases = try #require(Self.corpus["cases"] as? [[String: Any]])
        let fs = try #require(Self.corpus["fs"] as? [String: Any])
        #expect(cases.count >= 40)
        for c in cases {
            let name = c["name"] as? String ?? "?"
            let folder = try Self.makeFolder(fs, extra: c["extra_dirs"] as? [String] ?? [])
            defer { try? FileManager.default.removeItem(atPath: folder.t) }
            let expect = try #require(folder.subst(c["expect"] as Any) as? [String: Any], "\(name)")
            let frame = folder.subst(c["frame"] as Any) as? [String: Any]
            let text: String
            if let raw = c["frame_text"] as? String {
                text = folder.subst(raw)
            } else {
                let data = try JSONSerialization.data(withJSONObject: try #require(frame, "\(name)"))
                text = String(decoding: data, as: UTF8.self)
            }
            let result = AgentPanePathPolicy.checkNow(text, scope: Self.scope(c["scope"] as? [String: Any] ?? [:], folder))
            if let want = expect["refusal"] as? [String: Any] {
                guard case .failure(let refusal) = result else {
                    Issue.record("\(name): checked, the cases refuse it")
                    continue
                }
                #expect(refusal.error.rawValue == want["error"] as? String, "\(name)")
                #expect(refusal.requestID == want["id"] as? String, "\(name)")
                #expect(refusal.method == want["method"] as? String, "\(name)")
                #expect(refusal.outsidePath == want["outside_path"] as? String, "\(name)")
                #expect(refusal.outsideIsHomeOrAbove == (want["outside_is_home_or_above"] as? Bool ?? false), "\(name)")
                #expect(refusal.reason == want["reason"] as? String, "\(name)")
                #expect(refusal.missingPath == want["missing_path"] as? String, "\(name)")
                #expect(refusal.detail == want["detail"] as? String, "\(name)")
                continue
            }
            guard case .success(let checked) = result else {
                Issue.record("\(name): refused, the cases check it: \(result)")
                continue
            }
            #expect(checked.gestureRootsUsed.sorted() == (expect["used"] as? [String] ?? []), "\(name)")
            if expect["unchanged"] as? Bool == true {
                #expect(checked.text == text, "\(name)")
                continue
            }
            var wantFrame = try #require(frame, "\(name)")
            wantFrame["params"] = expect["params"]
            let got = try JSONSerialization.jsonObject(with: Data(checked.text.utf8)) as? NSDictionary
            #expect(got?.isEqual(to: wantFrame) == true, "\(name): \(checked.text)")
        }
    }
}
