#if os(iOS) && DEBUG
import CmuxMobileModel
import CmuxMobileWorkspaces
import Foundation

/// `-cmux-mobile-demo inline-composer`: the Workspaces list's inline task composer, end to end, for
/// its recording: the capsule at rest, a tap opening it with the keyboard, a prompt typed a few
/// characters at a time and grown to several lines, closed with the draft kept in the capsule,
/// opened again and sent (the new row comes in, the capsule says where it started), then a start
/// the Mac refuses (the draft comes back with the Mac's words under it).
extension DemoDriver {
    func inlineComposer() async {
        shell.tab = .workspaces
        await pause(2.0)
        InlineComposerDemo.post(.open)
        await pause(1.2)
        await typeSlowly("fix the flaky reconnect test")
        await pause(0.6)
        await typeSlowly(" in cmux-tui,\nthen add a regression flow for it\nand open a PR against feat-cmux-next", from: "fix the flaky reconnect test")
        await pause(1.6)
        InlineComposerDemo.post(.close)
        await pause(1.8)
        InlineComposerDemo.post(.open)
        await pause(1.2)
        InlineComposerDemo.post(.send)
        await pause(3.2)
        // A start the Mac refuses: the draft comes back, with why (the live Mac's words for a folder
        // it has no workspace in; a paired phone has Full access, so never a trust question).
        shell.mockCreation.failNext = "Agent chats start in a folder that's open on the Mac. Open a workspace there first (New Workspace › Open Folder…), then start the chat."
        shell.mockCreation.failNextForPerson = true
        InlineComposerDemo.post(.open)
        await pause(0.8)
        await typeSlowly("summarize today's CI failures")
        await pause(0.6)
        InlineComposerDemo.post(.send)
        await pause(3.5)
        InlineComposerDemo.post(.close)
        await pause(1.5)
    }

    /// Types `text` after `prefix` a few characters at a time, as a person would.
    private func typeSlowly(_ text: String, from prefix: String = "") async {
        var typed = prefix
        for chunk in text.chunked(by: 3) {
            typed += chunk
            InlineComposerDemo.post(.type(typed))
            await pause(0.07)
        }
    }
}

private extension String {
    func chunked(by size: Int) -> [String] {
        var out: [String] = []
        var index = startIndex
        while index < endIndex {
            let end = self.index(index, offsetBy: size, limitedBy: endIndex) ?? endIndex
            out.append(String(self[index..<end]))
            index = end
        }
        return out
    }
}
#endif
