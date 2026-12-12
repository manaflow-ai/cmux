import { describe, expect, test } from "bun:test";
import { DEFAULT_CHAT_DISPLAY } from "../chatDisplay";
import { transcriptColumn } from "../model";
import { FLOAT_MARGIN, inlines, sessionInfoOverChat } from "./sessionInfoModel";
import { SESSION_INFO_WIDTH } from "./sessionInfoState";

/// Session Info must not cover the thread by default (Leo, 2026-12-12: "the session info is now somehow
/// in swift and covers the entire thing"). #80920 flipped the default to an inline band over the
/// transcript; this guards the default placement and the gutter geometry at wide and narrow panes.
describe("Session Info does not cover the transcript", () => {
  test("the default placement is the gutter overlay, not the inline band", () => {
    expect(inlines(DEFAULT_CHAT_DISPLAY.sessionInfo)).toBe(false);
    expect(DEFAULT_CHAT_DISPLAY.sessionInfo).toBe("overlay");
  });

  test("at default and narrow pane widths the panel fits the gutter or yields to push", () => {
    for (const pane of [420, 600, 760, 900, 1100, 1400, 1800]) {
      const gutter = transcriptColumn(pane).inset;
      expect(sessionInfoOverChat(pane, SESSION_INFO_WIDTH.fallback)).toBe(
        SESSION_INFO_WIDTH.fallback + 2 * FLOAT_MARGIN > gutter,
      );
    }
  });
});
