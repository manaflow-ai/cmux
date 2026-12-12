// Leo: "on loading agent chats, the center new tab page composer is there for a while until the transcript
// properly loads. so you get an invisible text area there, and the focus is also there; the caret blinks in the center."
// The prerendered `#nt-boot` composer goes the moment the page knows it is a chat, not once the chat is drawn.
import { describe, expect, test } from "bun:test";
import { newTabBootOutlivesPage } from "../src/agent-session/acpmux/newtab/bootHandoff";

describe("prerendered New Tab boot on a loading chat", () => {
  const minimalNewTab = { showsWhatItIs: false, rendersMinimalNewTab: true, loadsChat: false };

  test("a page loading a chat dismisses the boot before the chat is drawn", () => {
    expect(newTabBootOutlivesPage({ ...minimalNewTab, rendersMinimalNewTab: false, loadsChat: true })).toBe(true);
    expect(newTabBootOutlivesPage({ ...minimalNewTab, loadsChat: true })).toBe(true);
  });

  test("a minimal New Tab page keeps its boot until React's page takes over", () => {
    expect(newTabBootOutlivesPage(minimalNewTab)).toBe(false);
    expect(newTabBootOutlivesPage({ ...minimalNewTab, showsWhatItIs: true })).toBe(false);
  });

  test("a page that shows something other than the minimal New Tab dismisses the boot once it shows", () => {
    expect(newTabBootOutlivesPage({ ...minimalNewTab, rendersMinimalNewTab: false })).toBe(false);
    expect(newTabBootOutlivesPage({ ...minimalNewTab, rendersMinimalNewTab: false, showsWhatItIs: true })).toBe(true);
  });
});
