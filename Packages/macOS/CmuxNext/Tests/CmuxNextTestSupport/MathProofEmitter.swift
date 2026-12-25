public import AppKit
public import CoreGraphics
public import Foundation

/// Mathematical comparison operator emitted into `CMUX_MATH_PROOF` JSON lines and evaluated
/// by `scripts/cmux-next/ui_proof_math.py`.
public nonisolated enum MathProofOp: String, Sendable {
    case eq = "=="
    case ne = "!="
    case lte = "<="
    case lt = "<"
    case gte = ">="
    case gt = ">"
    case approx = "approx"
}

/// Lightweight, opt-in math-proof & direct-render emitter for fast headless Swift tests.
///
/// Inactive (zero I/O, zero allocations) unless `CMUX_MATH_PROOF_OUT` is set in the process
/// environment. When enabled:
/// - `record(...)` prints a `CMUX_MATH_PROOF: <json>` line to stdout and appends `<json>`
///   to the file path in `CMUX_MATH_PROOF_OUT` (unless set to `"1"` or `"stdout"`).
/// - `renderView(_:name:)` rasterizes an `NSView` directly to PNG via AppKit bitmap caching
///   into `CMUX_MATH_PROOF_RENDERS_DIR` (or `<dirname(CMUX_MATH_PROOF_OUT)>/renders`) and
///   emits a `CMUX_MATH_PROOF_RENDER: <json>` line.
public nonisolated enum MathProofEmitter {
    public static let outEnvKey = "CMUX_MATH_PROOF_OUT"
    public static let rendersDirEnvKey = "CMUX_MATH_PROOF_RENDERS_DIR"
    public static let assertionPrefix = "CMUX_MATH_PROOF: "
    public static let renderPrefix = "CMUX_MATH_PROOF_RENDER: "

    private static let writeLock = NSLock()

    /// True only when `CMUX_MATH_PROOF_OUT` is set to a non-empty value.
    public static var isEnabled: Bool {
        guard let raw = ProcessInfo.processInfo.environment[outEnvKey] else { return false }
        return !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Output JSONL file path when `CMUX_MATH_PROOF_OUT` names a file (not `"1"` / `"stdout"`).
    public static var outputFileURL: URL? {
        guard let raw = ProcessInfo.processInfo.environment[outEnvKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty
        else { return nil }
        let lowered = raw.lowercased()
        if lowered == "1" || lowered == "true" || lowered == "stdout" {
            return nil
        }
        return URL(fileURLWithPath: raw)
    }

    /// Directory where rendered PNGs are written when `renderView(_:name:)` is called.
    public static var rendersDirectoryURL: URL? {
        if let explicit = ProcessInfo.processInfo.environment[rendersDirEnvKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty
        {
            return URL(fileURLWithPath: explicit, isDirectory: true)
        }
        if let outURL = outputFileURL {
            return outURL.deletingLastPathComponent().appendingPathComponent("renders", isDirectory: true)
        }
        return nil
    }

    public static func record(
        _ name: String,
        op: MathProofOp,
        actual: Double,
        expected: Double,
        unit: String = "",
        tol: Double? = nil,
        source: String? = nil
    ) {
        guard isEnabled else { return }
        var payload: [String: Any] = [
            "kind": "assertion",
            "name": name,
            "op": op.rawValue,
            "actual": jsonSafeNumber(actual),
            "expected": jsonSafeNumber(expected),
            "unit": unit,
        ]
        if let tol {
            payload["tol"] = jsonSafeNumber(tol)
        }
        if let source, !source.isEmpty {
            payload["source"] = source
        }
        emit(prefix: assertionPrefix, payload: payload)
    }

    public static func record(
        _ name: String,
        op: MathProofOp,
        actual: CGFloat,
        expected: CGFloat,
        unit: String = "pt",
        tol: Double? = nil,
        source: String? = nil
    ) {
        record(name, op: op, actual: Double(actual), expected: Double(expected), unit: unit, tol: tol, source: source)
    }

    public static func record(
        _ name: String,
        op: MathProofOp,
        actual: Int,
        expected: Int,
        unit: String = "",
        source: String? = nil
    ) {
        guard isEnabled else { return }
        var payload: [String: Any] = [
            "kind": "assertion",
            "name": name,
            "op": op.rawValue,
            "actual": actual,
            "expected": expected,
            "unit": unit,
        ]
        if let source, !source.isEmpty {
            payload["source"] = source
        }
        emit(prefix: assertionPrefix, payload: payload)
    }

    public static func record(
        _ name: String,
        op: MathProofOp,
        actual: Bool,
        expected: Bool,
        source: String? = nil
    ) {
        guard isEnabled else { return }
        var payload: [String: Any] = [
            "kind": "assertion",
            "name": name,
            "op": op.rawValue,
            "actual": actual,
            "expected": expected,
            "unit": "",
        ]
        if let source, !source.isEmpty {
            payload["source"] = source
        }
        emit(prefix: assertionPrefix, payload: payload)
    }

    public static func record(
        _ name: String,
        op: MathProofOp,
        actual: String,
        expected: String,
        source: String? = nil
    ) {
        guard isEnabled else { return }
        var payload: [String: Any] = [
            "kind": "assertion",
            "name": name,
            "op": op.rawValue,
            "actual": actual,
            "expected": expected,
            "unit": "",
        ]
        if let source, !source.isEmpty {
            payload["source"] = source
        }
        emit(prefix: assertionPrefix, payload: payload)
    }

    /// Rasterizes `view` synchronously into a PNG in `rendersDirectoryURL` (headless-safe, no
    /// Screen Recording permission needed) and emits a `CMUX_MATH_PROOF_RENDER:` record.
    @MainActor
    @discardableResult
    public static func renderView(_ view: NSView, name: String, source: String? = nil) -> String? {
        guard isEnabled, let dirURL = rendersDirectoryURL else { return nil }
        view.layoutSubtreeIfNeeded()
        let bounds = view.bounds
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        guard let rep = view.bitmapImageRepForCachingDisplay(in: bounds) else { return nil }
        view.cacheDisplay(in: bounds, to: rep)
        guard let pngData = rep.representation(using: .png, properties: [:]) else { return nil }

        let safeName = sanitizeFilename(name)
        let fileURL = dirURL.appendingPathComponent("\(safeName).png")
        do {
            try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
            try pngData.write(to: fileURL, options: .atomic)
        } catch {
            return nil
        }

        var payload: [String: Any] = [
            "kind": "render",
            "name": name,
            "path": fileURL.path,
            "width": rep.pixelsWide,
            "height": rep.pixelsHigh,
        ]
        if let source, !source.isEmpty {
            payload["source"] = source
        }
        emit(prefix: renderPrefix, payload: payload)
        return fileURL.path
    }

    private static func jsonSafeNumber(_ value: Double) -> Any {
        if value.isNaN { return "NaN" }
        if value == .infinity { return "Infinity" }
        if value == -.infinity { return "-Infinity" }
        return value
    }

    private static func sanitizeFilename(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" }
        let collapsed = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return collapsed.isEmpty ? "render" : collapsed
    }

    private static func emit(prefix: String, payload: [String: Any]) {
        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              let jsonLine = String(data: data, encoding: .utf8)
        else { return }

        writeLock.lock()
        defer { writeLock.unlock() }

        let stdoutLine = "\(prefix)\(jsonLine)\n"
        if let stdoutData = stdoutLine.data(using: .utf8) {
            FileHandle.standardOutput.write(stdoutData)
        }

        if let outURL = outputFileURL {
            do {
                try FileManager.default.createDirectory(
                    at: outURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                let fileLine = "\(jsonLine)\n"
                guard let lineData = fileLine.data(using: .utf8) else { return }
                if FileManager.default.fileExists(atPath: outURL.path) {
                    let handle = try FileHandle(forWritingTo: outURL)
                    defer { try? handle.close() }
                    try handle.seekToEnd()
                    try handle.write(contentsOf: lineData)
                } else {
                    try lineData.write(to: outURL, options: .atomic)
                }
            } catch {
                // Best-effort file mirror; stdout already carries the authoritative line.
            }
        }
    }
}
