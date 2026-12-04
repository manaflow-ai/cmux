// The composer hat is the chat's: a pane that shows one of its subagents (its own pane right of the
// chat, or the chat's pane opened on it) draws none, as it draws none of the chat's turn controls.
// runningTray.ts `chatHatShows`, read by App.tsx `hasTray`.
import { describe, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { chatHatShows, COMPOSER_HAT_SHOWN } from "./runningTray";

const chat = { quick: false, freshView: false, subagent: undefined, running: 1, finished: 0 };

describe("chatHatShows", () => {
  test("the chat's own pane shows the hat while something runs or lingers", () => {
    expect(chatHatShows(chat)).toBe(true);
    expect(chatHatShows({ ...chat, running: 0, finished: 1 })).toBe(true);
  });

  test("a pane showing a subagent shows no hat, running or finished", () => {
    expect(chatHatShows({ ...chat, subagent: "agent-4" })).toBe(false);
    expect(chatHatShows({ ...chat, subagent: "agent-4", running: 0, finished: 1 })).toBe(false);
  });

  test("nothing to list, a quick panel or a fresh view shows no hat", () => {
    expect(chatHatShows({ ...chat, running: 0 })).toBe(false);
    expect(chatHatShows({ ...chat, quick: true })).toBe(false);
    expect(chatHatShows({ ...chat, freshView: true })).toBe(false);
  });

  test("the pane reads the subagent it shows or opens on", () => {
    const app = readFileSync(new URL("../App.tsx", import.meta.url), "utf8");
    expect(app).toMatch(/const hasTray =\s*COMPOSER_HAT_SHOWN &&\s*chatHatShows\(\{[^}]*subagent: shownSubagentId,/);
  });

  test("the hat is off for now: no chat draws it", () => {
    expect(COMPOSER_HAT_SHOWN).toBe(false);
  });
});
