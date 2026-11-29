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
        let agentID = key.hasPrefix("agent_") && key.count <= 64 && key.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "_") }
        return agentID ? "v1/chiefs/\(key)" : nil
    }

    /// What the local route takes as a Chief id (backend LOCAL_CHIEF_ID): 1 to 64 of A-Z a-z 0-9 _ -.
    static func isLocalID(_ id: String) -> Bool {
        (1...64).contains(id.count) && id.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-") }
    }

    /// The computer's status; nil when signed out, not reached, or not the owner.
    @MainActor
    public func status() async -> HomeChiefComputer.Status? {
        guard let base = agent().flatMap(Self.base(of:)), let reply = try? await send("GET", "\(base)/computer", nil),
              reply.status == 200 else { return nil }
        return HomeChiefComputer.Status(json: reply.body)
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

    /// The cmux Computer Use session the person's Computer tab reads and drives a Cloud machine as (`cli:person`;
    /// cmux-tui cli/computer_use.rs CMUX_COMPUTER_USE_SESSION): its own, so its screen reads never stand for the
    /// Chief's looks (`cli:chief`), and the person's clicks map through the last frame the tab showed them.
    static let machineSession = "person"

    /// The shell that captures a Cloud machine's screen with the machine's own cmux Computer Use (`cmux computer-use
    /// screenshot` on its cmux daemon, session ``machineSession``), run through the machine's exec. It prints the
    /// frame inline (`frame:` and base64, a JPEG when the machine has Pillow, else the PNG) so one exec round trip
    /// brings it back. The agent cursor is drawn on the machine's display, so the frame shows it where the Chief acts
    /// and no pointer is printed. The file stays for ``machineScreenFile``'s read when no frame line came.
    public static let machineScreenCommand = #"""
    export HOME=/home/cmux PATH=/opt/cmux/current/bin:$PATH CMUX_COMPUTER_USE_SESSION=person
    mkdir -p /home/cmux/.cache/cmux-computer && rm -f /home/cmux/.cache/cmux-computer/panel.png
    cmux --json --session cloud computer-use screenshot --out /home/cmux/.cache/cmux-computer/panel.png >/dev/null && test -s /home/cmux/.cache/cmux-computer/panel.png || exit 1
    printf 'frame:'
    python3 -c 'import sys,io,base64;from PIL import Image;i=Image.open(sys.argv[1]).convert("RGB");b=io.BytesIO();i.save(b,"JPEG",quality=72);sys.stdout.write(base64.b64encode(b.getvalue()).decode())' /home/cmux/.cache/cmux-computer/panel.png 2>/dev/null || base64 -w0 /home/cmux/.cache/cmux-computer/panel.png
    echo
    """#

    /// The shell that hides the Chief's agent cursor on a Cloud machine's display when the person takes over: one
    /// call as the Chief's session (`cli:chief`, cmux-tui cli/mcp/cloud_tools.rs) without CMUX_COMPUTER_USE_CURSOR_STAYS,
    /// which idles that session, so its cursor hides at once instead of after the worker's linger.
    public static let machineChiefCursorHideCommand =
        "export HOME=/home/cmux PATH=/opt/cmux/current/bin:$PATH CMUX_COMPUTER_USE_SESSION=chief; cmux --session cloud computer-use status >/dev/null 2>&1 || true"

    /// The frame ``machineScreenCommand`` printed inline, as base64; nil when it printed none.
    public static func machineFrame(_ output: String) -> String? {
        for line in output.split(separator: "\n", omittingEmptySubsequences: true) where line.hasPrefix("frame:") {
            let value = line.dropFirst("frame:".count).trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : value
        }
        return nil
    }

    /// The pointer in the screen's pixels, from what a screen command printed (a JSON object after the frame); nil
    /// when it did not say, as ``machineScreenCommand`` never does (the frame itself shows the agent cursor).
    public static func machinePointer(_ output: String) -> CGPoint? {
        let rest = output.split(separator: "\n").filter { !$0.hasPrefix("frame:") }.joined(separator: "\n")
        guard let start = rest.firstIndex(of: "{"), let data = String(rest[start...]).data(using: .utf8),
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
