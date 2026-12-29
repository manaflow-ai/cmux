public import CoreGraphics
import Foundation
import ImageIO

/// The Chief's computer through the Cloud service as its signed-in owner (backend chief-brain/routes.ts):
/// `GET v1/chiefs/<agent>/computer` for its state and `GET v1/chiefs/<agent>/computer/screen` for a
/// JPEG of its screen while it runs. Read only: neither starts, wakes nor drives the computer.
///
/// A Chief of this Mac has no agent id: its computer is the same Chief computer under the owner's session and
/// the Mac's id for it (backend chief-brain/local-computer-routes.ts, `v1/local-chiefs/<id>/computer…`), keyed
/// here as `local:<id>` (``localKey(_:)``) wherever an agent id goes.
public nonisolated struct HomeChiefComputerRoute: Sendable {
    /// The Chief's computer key: its agent id (`agent_…`), or `local:<id>` for a Chief of this Mac; nil for none.
    let agent: @MainActor @Sendable () -> String?
    let send: HomeChiefHostedEngine.Send

    public init(agent: @escaping @MainActor @Sendable () -> String?, send: @escaping HomeChiefHostedEngine.Send) {
        self.agent = agent
        self.send = send
    }

    /// The key of a Chief of this Mac's own computer: `local:<id>` for its conversation `id`; nil for an id the route does not take.
    public static func localKey(_ id: String) -> String? {
        isLocalID(id) ? "local:\(id)" : nil
    }

    /// A computer key's Worker path (`v1/chiefs/<agent>` or `v1/local-chiefs/<id>`); nil for anything else, which never reaches a path.
    public static func base(of key: String) -> String? {
        if key.hasPrefix("local:") {
            let id = String(key.dropFirst("local:".count))
            return isLocalID(id) ? "v1/local-chiefs/\(id)" : nil
        }
        let agentID = key.hasPrefix("agent_") && key.utf8.count <= 64 && key.utf8.allSatisfy { isASCIIAlphaNum($0) || $0 == 0x5F }
        return agentID ? "v1/chiefs/\(key)" : nil
    }

    /// What the local route takes as a Chief id (backend LOCAL_CHIEF_ID): 1 to 64 of A-Z a-z 0-9 _ -.
    static func isLocalID(_ id: String) -> Bool {
        let len = id.utf8.count
        return len >= 1 && len <= 64 && id.utf8.allSatisfy { isASCIIAlphaNum($0) || $0 == 0x5F || $0 == 0x2D }
    }

    @inline(__always)
    private static func isASCIIAlphaNum(_ b: UInt8) -> Bool {
        (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
    }

    /// The computer's status; nil when signed out, not reached, or not the owner.
    @MainActor
    public func status() async -> HomeChiefComputer.Status? {
        guard let base = agent().flatMap(Self.base(of:)), let reply = try? await send("GET", "\(base)/computer", nil),
              reply.status == 200 else { return nil }
        return await Self.decodeStatus(reply.body)
    }

    @concurrent nonisolated private static func decodeStatus(_ body: Data) async -> HomeChiefComputer.Status? {
        HomeChiefComputer.Status(json: body)
    }

    /// The screen now, decoded off the main thread; nil while it sleeps or when not reached.
    @MainActor
    public func screen() async -> CGImage? {
        guard let base = agent().flatMap(Self.base(of:)), let reply = try? await send("GET", "\(base)/computer/screen", nil),
              reply.status == 200 else { return nil }
        return await Self.decode(reply.body)
    }

    /// Where a Cloud machine's screen is written for the Computer tab (its own file: the Chief's `screenshot` has another).
    public static let machineScreenFile = "/home/cmux/.cache/cmux-computer/panel.png"

    /// The shell that captures a Cloud machine's screen: the steps of `cmux cloud computer screenshot`
    /// (cloud_tools.rs DESKTOP_PRELUDE and its `screenshot` op), run through the machine's exec. It prints the frame
    /// inline (`frame:` and base64, a JPEG when the machine has Pillow, else the PNG) so one exec round trip brings
    /// it back, then the pointer's JSON. The file stays for ``machineScreenFile``'s read when no frame line came.
    public static let machineScreenCommand = #"""
    export HOME=/home/cmux PATH=/opt/cmux/current/bin:$PATH DISPLAY=:99 XAUTHORITY=/home/cmux/.cache/cmux-display/Xauthority-99 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/cmux-agent-a11y-99/bus
    cmux-cua status >/dev/null 2>&1 || sudo -n systemctl start cmux-agent-cua.service >/dev/null 2>&1 || exit 1
    scope=$(cmux-cua call get_config '{}' 2>/dev/null | sed -n 's/^[[:space:]]*"capture_scope":[[:space:]]*"\([a-z]*\)".*/\1/p')
    if [ "$scope" != desktop ]; then cmux-cua call set_config '{"capture_scope":"desktop"}' >/dev/null || exit 1; fi
    mkdir -p /home/cmux/.cache/cmux-computer && rm -f /home/cmux/.cache/cmux-computer/panel.png
    cmux-cua call get_desktop_state '{"screenshot_out_file":"/home/cmux/.cache/cmux-computer/panel.png"}' >/dev/null && test -s /home/cmux/.cache/cmux-computer/panel.png || exit 1
    printf 'frame:'
    python3 -c 'import sys,io,base64;from PIL import Image;i=Image.open(sys.argv[1]).convert("RGB");b=io.BytesIO();i.save(b,"JPEG",quality=72);sys.stdout.write(base64.b64encode(b.getvalue()).decode())' /home/cmux/.cache/cmux-computer/panel.png 2>/dev/null || base64 -w0 /home/cmux/.cache/cmux-computer/panel.png
    echo
    cmux-cua call get_cursor_position '{}' 2>/dev/null || true
    """#

    @inline(__always)
    private static func isASCIIWhitespace(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x0B || b == 0x0C
    }

    @inline(__always)
    private static func isFramePrefix(_ buf: UnsafeBufferPointer<UInt8>, at start: Int, end: Int) -> Bool {
        end - start >= 6
            && buf[start] == 0x66      // 'f'
            && buf[start + 1] == 0x72  // 'r'
            && buf[start + 2] == 0x61  // 'a'
            && buf[start + 3] == 0x6D  // 'm'
            && buf[start + 4] == 0x65  // 'e'
            && buf[start + 5] == 0x3A  // ':'
    }

    @inline(__always)
    private static func findNewline(_ buf: UnsafeBufferPointer<UInt8>, from start: Int) -> Int {
        let count = buf.count
        if let base = buf.baseAddress, start < count {
            if let found = memchr(base.advanced(by: start), 0x0A, count - start) {
                return base.distance(to: found.assumingMemoryBound(to: UInt8.self))
            }
            return count
        }
        var idx = start
        while idx < count, buf[idx] != 0x0A { idx += 1 }
        return idx
    }

    /// The frame ``machineScreenCommand`` printed inline, as base64; nil when it printed none.
    public static func machineFrame(_ output: String) -> String? {
        var copy = output
        return copy.withUTF8 { buf in
            let count = buf.count
            var lineStart = 0
            while lineStart < count {
                let lineEnd = findNewline(buf, from: lineStart)
                if lineEnd > lineStart, isFramePrefix(buf, at: lineStart, end: lineEnd) {
                    var s = lineStart + 6
                    var e = lineEnd
                    while s < e, isASCIIWhitespace(buf[s]) { s += 1 }
                    while e > s, isASCIIWhitespace(buf[e - 1]) { e -= 1 }
                    if s < e, (buf[s] >= 0x80 || buf[e - 1] >= 0x80) {
                        let raw = String(decoding: buf[(lineStart + 6)..<lineEnd], as: UTF8.self)
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        return raw.isEmpty ? nil : raw
                    }
                    guard s < e else { return nil }
                    return String(decoding: buf[s..<e], as: UTF8.self)
                }
                lineStart = lineEnd + 1
            }
            return nil
        }
    }

    /// The pointer in the screen's pixels, from what ``machineScreenCommand`` printed; nil when it did not say.
    public static func machinePointer(_ output: String) -> CGPoint? {
        var copy = output
        let payload: Data? = copy.withUTF8 { buf in
            let count = buf.count
            var tail: [UInt8] = []
            var braceOffset: Int?
            var lineStart = 0
            while lineStart < count {
                let lineEnd = findNewline(buf, from: lineStart)
                if lineEnd > lineStart, !isFramePrefix(buf, at: lineStart, end: lineEnd) {
                    if !tail.isEmpty { tail.append(0x0A) }
                    if braceOffset == nil {
                        for i in lineStart..<lineEnd where buf[i] == 0x7B {  // '{'
                            braceOffset = tail.count + (i - lineStart)
                            break
                        }
                    }
                    tail.append(contentsOf: buf[lineStart..<lineEnd])
                }
                lineStart = lineEnd + 1
            }
            guard let start = braceOffset else { return nil }
            return Data(tail[start...])
        }
        guard let data = payload,
              let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let x = (value["x"] as? NSNumber)?.doubleValue, let y = (value["y"] as? NSNumber)?.doubleValue else { return nil }
        return CGPoint(x: x, y: y)
    }

    /// A screen file's bytes as the Cloud API answers them, decoded off the main thread; nil for anything else.
    /// `@concurrent`: the base64 of a frame is a megabyte or more, and its decode ran on the caller's actor
    /// (the main one) about once a second while the Computer tab showed.
    @concurrent
    public static func image(base64: String) async -> CGImage? {
        guard let data = Data(base64Encoded: base64) else { return nil }
        return await decode(data)
    }

    /// What one ``machineScreenCommand`` run printed: its frame, decoded, and the pointer.
    public struct MachineCapture: Sendable {
        public var image: CGImage?
        public var pointer: CGPoint?
    }

    /// Reads ``machineScreenCommand``'s output off the main thread: the split of a megabyte of text, the
    /// base64 and the image decode never run on the caller's actor.
    @concurrent
    public static func machineCapture(_ output: String) async -> MachineCapture {
        let pointer = machinePointer(output)
        guard let frame = machineFrame(output) else { return MachineCapture(image: nil, pointer: pointer) }
        return MachineCapture(image: await image(base64: frame), pointer: pointer)
    }

    @concurrent
    static func decode(_ data: Data) async -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }
}
