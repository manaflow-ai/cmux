#if os(macOS)
import Foundation
import Testing

/// End-to-end Mach-O proof that Interposer.swift supports:
/// 1. Patch 1 adding a brand-new Swift file (NewHelper.swift) called from an edited existing file.
/// 2. Patch 2 editing ONLY NewHelper.swift and repointing calls inside Patch 1's image.
/// 3. Patch 3 changing the memory layout of a type introduced by Patch 1 -> refused cleanly.
/// 4. Rolling back Patch 2 -> back to Patch 1, then rolling back Patch 1 -> back to base.
@Suite("NewFileReinterposeTests")
struct NewFileReinterposeTests {
    @Test func newSwiftFilePatchesRepatchesLayoutChecksAndRollsBack() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-livecode-newfile-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let interposer = packageRoot.appendingPathComponent("Sources/CmuxLiveCode/Interposer.swift")
        let liveFolder = packageRoot.appendingPathComponent("Sources/CmuxLiveCode/LiveFolder.swift")

        let existing = dir.appendingPathComponent("Existing.swift")
        try """
        public enum Existing {
            public static func greet() -> String { "base-v0" }
        }
        """.write(to: existing, atomically: true, encoding: .utf8)

        let mainSwift = dir.appendingPathComponent("main.swift")
        try """
        import Foundation
        var current: [String: UnsafeRawPointer] = [:]
        var stack: [Interposer.Applied] = []

        @MainActor func apply(_ path: String) throws -> Int {
            let handle = try Interposer.load(path)
            let applied = try Interposer.apply(handle: handle, dylib: path, current: &current, priorImages: stack.map(\\.image))
            stack.append(applied)
            return applied.after.count
        }
        @MainActor func undo() throws {
            let last = stack.removeLast()
            _ = try Interposer.revert(last, current: &current, priorImages: stack.map(\\.image))
        }

        print("BASE=\\(Existing.greet())")
        _ = try apply(CommandLine.arguments[1])
        print("P1=\\(Existing.greet())")
        _ = try apply(CommandLine.arguments[2])
        print("P2=\\(Existing.greet())")
        do {
            _ = try apply(CommandLine.arguments[3])
            print("P3=UNEXPECTED_OK")
        } catch let error as LiveCodeError {
            print("P3=REFUSED:\\(error)")
        }
        print("AFTER_P3=\\(Existing.greet())")
        try undo()
        print("UNDO_P2=\\(Existing.greet())")
        try undo()
        print("UNDO_P1=\\(Existing.greet())")
        """.write(to: mainSwift, atomically: true, encoding: .utf8)

        let sdk = try run("/usr/bin/xcrun", ["--show-sdk-path"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let frontend = try run("/usr/bin/xcrun", ["--find", "swift-frontend"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let swiftc = try run("/usr/bin/xcrun", ["--find", "swiftc"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let target = "arm64-apple-macos14.0"

        // Compile host sources one primary at a time, as the live-code build does.
        let hostSources = [existing.path, mainSwift.path, interposer.path, liveFolder.path]
        var hostObjects: [String] = []
        for (idx, src) in hostSources.enumerated() {
            let obj = dir.appendingPathComponent("host-\(idx).o").path
            let others = hostSources.filter { $0 != src }
            _ = try run(frontend, ["-frontend", "-c", "-swift-version", "6", "-Onone", "-enable-testing", "-module-name", "DemoHost",
                                   "-sdk", sdk, "-target", target, "-primary-file", src] + others + ["-o", obj])
            hostObjects.append(obj)
        }
        let hostBin = dir.appendingPathComponent("host").path
        _ = try run(swiftc, ["-sdk", sdk, "-target", target] + hostObjects + [
            "-o", hostBin, "-Xlinker", "-no_fixup_chains", "-Xlinker", "-no_deduplicate", "-Xlinker", "-export_dynamic"
        ])
        let exports = try run("/usr/bin/xcrun", ["dyld_info", "-exports", hostBin])
        let hostInterposable = dir.appendingPathComponent("host-interposable.txt").path
        let hostSyms = Set(exports.components(separatedBy: .whitespacesAndNewlines)
            .filter { $0.hasPrefix("_$s") && $0.contains("8DemoHost") }).sorted()
        try (hostSyms.joined(separator: "\n") + "\n").write(toFile: hostInterposable, atomically: true, encoding: .utf8)
        _ = try run(swiftc, ["-sdk", sdk, "-target", target] + hostObjects + [
            "-o", hostBin, "-Xlinker", "-no_fixup_chains", "-Xlinker", "-no_deduplicate", "-Xlinker", "-export_dynamic",
            "-Xlinker", "-interposable_list", "-Xlinker", hostInterposable
        ])

        func linkPatch(_ objects: [String], name: String) throws -> String {
            let nmOut = try run("/usr/bin/nm", ["-m", "-U"] + objects)
            var syms = Set<String>()
            for line in nmOut.split(separator: "\n") {
                guard line.contains("(__TEXT,__text) external "), !line.contains("private external") else { continue }
                if let last = line.split(separator: " ").last, last.hasPrefix("_$s") {
                    syms.insert(String(last))
                }
            }
            let dylib = dir.appendingPathComponent(name).path
            var args = ["-emit-library"] + objects + [
                "-o", dylib, "-sdk", sdk, "-target", target, "-module-name", "Patch",
                "-Xlinker", "-undefined", "-Xlinker", "dynamic_lookup",
                "-Xlinker", "-no_fixup_chains", "-Xlinker", "-no_deduplicate",
            ]
            if !syms.isEmpty {
                let lst = dir.appendingPathComponent("\(name).interposable.txt").path
                try (syms.sorted().joined(separator: "\n") + "\n").write(toFile: lst, atomically: true, encoding: .utf8)
                args += ["-Xlinker", "-interposable_list", "-Xlinker", lst]
            }
            _ = try run(swiftc, args)
            _ = try run("/usr/bin/codesign", ["--force", "--timestamp=none", "--sign", "-", dylib])
            return dylib
        }

        // Patch 1: add NewHelper.swift with a new struct + edit Existing.swift to call it.
        let newHelper = dir.appendingPathComponent("NewHelper.swift")
        try """
        struct NewBox { var a: Int = 1 }
        enum NewHelper {
            static func suffix() -> String { "new-v1(\\(NewBox().a))" }
        }
        """.write(to: newHelper, atomically: true, encoding: .utf8)
        try """
        public enum Existing {
            public static func greet() -> String { "p1:" + NewHelper.suffix() }
        }
        """.write(to: existing, atomically: true, encoding: .utf8)

        let p1Existing = dir.appendingPathComponent("p1-existing.o").path
        let p1Helper = dir.appendingPathComponent("p1-helper.o").path
        _ = try run(frontend, ["-frontend", "-c", "-swift-version", "6", "-Onone", "-enable-testing", "-module-name", "DemoHost",
                               "-sdk", sdk, "-target", target,
                               "-primary-file", existing.path, "-primary-file", newHelper.path,
                               mainSwift.path, interposer.path, liveFolder.path,
                               "-o", p1Existing, "-o", p1Helper])
        let patch1 = try linkPatch([p1Existing, p1Helper], name: "patch1.dylib")

        // Patch 2: edit ONLY NewHelper.swift (same layout, new function body).
        try """
        struct NewBox { var a: Int = 2 }
        enum NewHelper {
            static func suffix() -> String { "new-v2(\\(NewBox().a))" }
        }
        """.write(to: newHelper, atomically: true, encoding: .utf8)
        let p2Helper = dir.appendingPathComponent("p2-helper.o").path
        _ = try run(frontend, ["-frontend", "-c", "-swift-version", "6", "-Onone", "-enable-testing", "-module-name", "DemoHost",
                               "-sdk", sdk, "-target", target,
                               "-primary-file", newHelper.path,
                               existing.path, mainSwift.path, interposer.path, liveFolder.path,
                               "-o", p2Helper])
        let patch2 = try linkPatch([p2Helper], name: "patch2.dylib")

        // Patch 3: add a stored property to NewBox (introduced in Patch 1) -> must be refused by layoutChanges!
        try """
        struct NewBox { var a: Int = 3; var b: Int = 99 }
        enum NewHelper {
            static func suffix() -> String { "new-v3(\\(NewBox().b))" }
        }
        """.write(to: newHelper, atomically: true, encoding: .utf8)
        let p3Helper = dir.appendingPathComponent("p3-helper.o").path
        _ = try run(frontend, ["-frontend", "-c", "-swift-version", "6", "-Onone", "-enable-testing", "-module-name", "DemoHost",
                               "-sdk", sdk, "-target", target,
                               "-primary-file", newHelper.path,
                               existing.path, mainSwift.path, interposer.path, liveFolder.path,
                               "-o", p3Helper])
        let patch3 = try linkPatch([p3Helper], name: "patch3.dylib")

        let output = try run(hostBin, [patch1, patch2, patch3])
        let lines = output.split(separator: "\n").map(String.init)
        #expect(lines.contains("BASE=base-v0"), "output:\n\(output)")
        #expect(lines.contains("P1=p1:new-v1(1)"), "output:\n\(output)")
        #expect(lines.contains("P2=p1:new-v2(2)"), "output:\n\(output)")
        #expect(lines.contains(where: { $0.hasPrefix("P3=REFUSED:") && $0.contains("stored properties changed") && $0.contains("NewBox") }), "output:\n\(output)")
        #expect(lines.contains("AFTER_P3=p1:new-v2(2)"), "output:\n\(output)")
        #expect(lines.contains("UNDO_P2=p1:new-v1(1)"), "output:\n\(output)")
        #expect(lines.contains("UNDO_P1=base-v0"), "output:\n\(output)")
    }

    private func run(_ exe: String, _ args: [String]) throws -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: exe)
        proc.arguments = args
        let out = Pipe(), err = Pipe()
        proc.standardOutput = out
        proc.standardError = err
        try proc.run()
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        let stdout = String(decoding: outData, as: UTF8.self)
        let stderr = String(decoding: errData, as: UTF8.self)
        if proc.terminationStatus != 0 {
            throw NSError(domain: "NewFileReinterposeTests", code: Int(proc.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: "\(exe) failed (\(proc.terminationStatus)):\n\(stdout)\n\(stderr)"])
        }
        return stdout
    }
}
#endif
