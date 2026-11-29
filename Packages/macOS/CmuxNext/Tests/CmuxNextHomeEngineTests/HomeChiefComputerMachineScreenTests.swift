import CoreGraphics
import Foundation
import ImageIO
@testable import CmuxNextHomeEngine
import Testing

@Suite struct HomeChiefComputerMachineScreenTests {
    @Test func theInlineFrameAndThePointerAreReadFromOneExecOutput() {
        let output = "frame:/9j/4AAQ\n{\n  \"x\": 120,\n  \"y\": 48\n}\n"
        #expect(HomeChiefComputerRoute.machineFrame(output) == "/9j/4AAQ")
        #expect(HomeChiefComputerRoute.machinePointer(output) == CGPoint(x: 120, y: 48))
    }

    @Test func anEmptyFrameLineFallsBackToTheFileRead() {
        let output = "frame:\n{\"x\": 1, \"y\": 2}\n"
        #expect(HomeChiefComputerRoute.machineFrame(output) == nil)
        #expect(HomeChiefComputerRoute.machinePointer(output) == CGPoint(x: 1, y: 2))
    }

    @Test func aFrameWithoutAPointerSaysNoPointer() {
        #expect(HomeChiefComputerRoute.machinePointer("frame:{abc\n") == nil)
    }

    /// The whole capture (split, base64, decode) is read off the main thread and brings back both.
    @Test func theCaptureDecodesTheFrameAndReadsThePointerOffTheMainThread() async throws {
        let png = try #require(Self.onePixelPNG())
        let output = "frame:\(png.base64EncodedString())\n{\"x\": 3, \"y\": 4}\n"
        let capture = await HomeChiefComputerRoute.machineCapture(output)
        #expect(capture.image?.width == 1)
        #expect(capture.pointer == CGPoint(x: 3, y: 4))
        let none = await HomeChiefComputerRoute.machineCapture("frame:\n")
        #expect(none.image == nil)
    }

    private static func onePixelPNG() -> Data? {
        guard let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let image = context.makeImage() else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}

/// https://github.com/manaflow-ai/cmux/issues/66185: the Computer tab reads and drives a Chief's Cloud machine with the machine's own cmux Computer Use (the
/// one the Chief's `cloud_computer` drives), as its own session, never the old `cmux-cua` driver.
@Suite struct HomeChiefComputerMachineComputerUseTests {
    @Test func theScreenIsTheMachinesComputerUseScreenshotAsThePersonsSession() {
        let command = HomeChiefComputerRoute.machineScreenCommand
        #expect(command.contains("CMUX_COMPUTER_USE_SESSION=\(HomeChiefComputerRoute.machineSession)"))
        #expect(command.contains("cmux --json --session cloud computer-use screenshot --out \(HomeChiefComputerRoute.machineScreenFile)"))
        // The person's reads never keep the agent cursor up.
        #expect(!command.contains("CMUX_COMPUTER_USE_CURSOR_STAYS"))
        for old in ["cmux-cua", "cmux-agent-cua", "get_cursor_position"] {
            #expect(!command.contains(old), "\(old)")
        }
    }

    @Test func thePersonsInputGoesThroughTheSameSessionAsTheFrameTheySaw() throws {
        let click = try #require(HomeChiefComputerRoute.machineInputCommand(.click(x: 10, y: 20, button: 3, count: 2)))
        #expect(click.contains("CMUX_COMPUTER_USE_SESSION=\(HomeChiefComputerRoute.machineSession);"))
        #expect(click.hasSuffix(#"cu_shown click '{"button":"right","count":2,"x":10,"y":20}'"#))
        // x and y map through the Computer tab's own frame file.
        #expect(click.contains(HomeChiefComputerRoute.machineScreenFile))
        #expect(!click.contains("cmux-cua") && !click.contains("agent-desktop") && !click.contains("CMUX_COMPUTER_USE_CURSOR_STAYS"))
        let typed = try #require(HomeChiefComputerRoute.machineInputCommand(.type("it's")))
        #expect(typed.hasSuffix(#"cu_front type_text '{"text":"it'\''s"}'"#))
        let key = try #require(HomeChiefComputerRoute.machineInputCommand(.key("ctrl + l")))
        #expect(key.hasSuffix(#"cu_front press_key '{"keys":"ctrl+l"}'"#))
        let scroll = try #require(HomeChiefComputerRoute.machineInputCommand(.scroll(x: 5, y: 6, direction: "up", amount: 3)))
        #expect(scroll.hasSuffix(#"cu_at scroll 'x y' '5 6' '{"dx":0,"dy":-3}'"#))
        let drag = try #require(HomeChiefComputerRoute.machineInputCommand(.drag(fromX: 1, fromY: 2, toX: 3, toY: 4)))
        #expect(drag.hasSuffix("cu_at drag 'from_x from_y to_x to_y' '1 2 3 4' '{}'"))
        #expect(HomeChiefComputerRoute.machineInputCommand(.move(x: 1, y: 2)) == nil)
    }

    /// Taking over hides the Chief's cursor at once: one call as the Chief's session that idles it.
    @Test func takingOverIdlesTheChiefsSession() {
        let command = HomeChiefComputerRoute.machineChiefCursorHideCommand
        #expect(command.contains("CMUX_COMPUTER_USE_SESSION=chief;"))
        #expect(command.contains("cmux --session cloud computer-use status"))
        #expect(!command.contains("CMUX_COMPUTER_USE_CURSOR_STAYS"))
    }

    /// The person's prelude is the Chief's (cloud_tools.rs DESKTOP_PRELUDE) as their own session, with their own files
    /// and without the Chief's Chrome helpers, so a fix to one reaches the other.
    @Test func thePersonsPreludeIsTheChiefsAsTheirOwnSession() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../../../cmux-tui/crates/cmux-tui/src/cli/mcp/cloud_tools.rs").standardizedFileURL
        guard let rust = try? String(contentsOf: root, encoding: .utf8) else { return }  // a package checkout without cmux-tui
        let open = ###"const DESKTOP_PRELUDE: &str = r##""###
        let start = try #require(rust.range(of: open)).upperBound
        let end = try #require(rust.range(of: ###""##;"###, range: start..<rust.endIndex)).lowerBound
        var chief = String(rust[start..<end])
            .replacingOccurrences(of: "CMUX_COMPUTER_USE_SESSION=chief CMUX_COMPUTER_USE_CURSOR_STAYS=1", with: "CMUX_COMPUTER_USE_SESSION=person")
            .replacingOccurrences(of: "/home/cmux/.cache/cmux-computer/screen.png", with: HomeChiefComputerRoute.machineScreenFile)
            .replacingOccurrences(of: "/home/cmux/.cache/cmux-computer/window.png", with: "/home/cmux/.cache/cmux-computer/panel-window.png")
        let helpers = try #require(chief.range(of: " app_windows() {"))
        chief = String(chief[..<helpers.lowerBound]) + " "
        #expect(HomeChiefComputerRoute.machineDesktopPrelude == chief)
    }
}
