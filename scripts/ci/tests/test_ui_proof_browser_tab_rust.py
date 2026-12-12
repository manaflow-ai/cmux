"""cmux#81424 (drive the tab the person linked) and #81426 (agent tab group with a name and colour) both read
cmux/ui-proof success "Touches nothing a user sees": no cmux-tui Rust path was visual. The browser-tab Rust is now."""
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import ui_proof_verdict as u  # noqa: E402

H = "cmux-tui/crates/"
PR_81424 = [H + "cmux-browser-host/js/api.js", H + "cmux-browser-host/js/guide.md", H + "cmux-browser-host/src/host_tests.rs",
            H + "cmux-tui-platform/src/browser_host_socket.rs", H + "cmux-tui/src/cli/mcp/transport.rs",
            H + "cmux-tui/src/cli/mcp/transport_tests.rs"]
PR_81426 = [H + "cmux-tui/src/cli/frontend_browser.rs", H + "cmux-tui/src/cli/frontend_browser/tests.rs",
            H + "cmux-tui/src/cli/wire.rs", H + "cmux-tui/src/cli/wire/created_by_stamp.rs",
            H + "cmux-tui/tests/browser_open_app.rs"]


class BrowserTabRustTest(unittest.TestCase):
    def test_the_two_prs_are_visual(self) -> None:
        self.assertEqual(u.affects(PR_81424), "app")
        self.assertEqual(u.affects(PR_81426), "app")

    def test_their_tests_and_docs_alone_are_not(self) -> None:
        for p in (H + "cmux-browser-host/src/host_tests.rs", H + "cmux-tui/src/cli/frontend_browser/tests.rs",
                  H + "cmux-browser-host/js/guide.md", H + "cmux-tui/tests/browser_open_app.rs"):
            with self.subTest(path=p):
                self.assertEqual(u.affects([p]), "")

    def test_other_rust_stays_unseen(self) -> None:
        self.assertEqual(u.affects([H + "x/src/lib.rs"]), "")


if __name__ == "__main__":
    unittest.main()
