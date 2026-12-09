// A watched Claude or Codex desktop session acpmux delivers into takes a reply where it runs; every other
// watched chat is taken over by a reply, as before.
import { describe, expect, test } from "bun:test";
import { bridgeGone, bridgedWatch, heldByTerminal, terminalWatch, watchedApp } from "./watchBannerModel";

describe("bridgedWatch", () => {
  test("a watched Claude chat the desktop bridge listed", () => {
    expect(bridgedWatch({ watching: "claude", tags: { bridge: "claude", origin: "claude-desktop" } })).toBe(true);
    expect(bridgedWatch({ watching: "claude", tags: { bridge: "claude", origin: "cli" } })).toBe(true);
  });

  test("a watched Codex chat the desktop bridge listed", () => {
    expect(bridgedWatch({ watching: "codex", tags: { bridge: "codex", origin: "codex_desktop" } })).toBe(true);
    expect(bridgedWatch({ watching: "claude", tags: { bridge: "codex" } })).toBe(false);
  });

  test("any other watched chat, or no watch, is not bridged", () => {
    expect(bridgedWatch({ watching: "claude", tags: { origin: "claude-desktop" } })).toBe(false);
    expect(bridgedWatch({ watching: "codex", tags: { bridge: "claude" } })).toBe(false);
    expect(bridgedWatch({ watching: null, tags: { bridge: "claude" } })).toBe(false);
    expect(bridgedWatch(undefined)).toBe(false);
  });
});

describe("terminalWatch", () => {
  test("a chat handed to a cmux terminal is a live view of it, not View Only", () => {
    expect(terminalWatch({ watching: "claude", tags: { bridge: "claude", via: "terminal" } })).toBe(true);
    expect(terminalWatch({ watching: "codex", tags: { bridge: "codex", via: "terminal" } })).toBe(true);
  });

  test("a desktop bridge chat, a stale tag or no watch is not", () => {
    expect(terminalWatch({ watching: "claude", tags: { bridge: "claude", origin: "cli" } })).toBe(false);
    expect(terminalWatch({ watching: "claude", tags: { via: "terminal" } })).toBe(false);
    expect(terminalWatch({ watching: null, tags: { bridge: "claude", via: "terminal" } })).toBe(false);
    expect(terminalWatch(undefined)).toBe(false);
  });
});

describe("bridgeGone", () => {
  test("only a read-only refusal sends the reply to Take Over", () => {
    expect(bridgeGone({ reason: "watch.read_only" })).toBe(true);
    expect(bridgeGone({ reason: "bridge.undelivered" })).toBe(false);
    expect(bridgeGone(new Error("x"))).toBe(false);
    expect(bridgeGone(null)).toBe(false);
  });
});

describe("heldByTerminal", () => {
  test("a chat whose conversation a terminal holds", () => {
    expect(heldByTerminal({ watching: "antigravity", tags: { held: "terminal" } })).toBe(true);
    expect(watchedApp("antigravity")).toBe("Antigravity");
  });

  test("a chat that follows its terminal, a plain watch, a stale tag or no watch is not", () => {
    expect(heldByTerminal({ watching: "claude", tags: { bridge: "claude", via: "terminal" } })).toBe(false);
    expect(heldByTerminal({ watching: "antigravity", tags: {} })).toBe(false);
    expect(heldByTerminal({ watching: null, tags: { held: "terminal" } })).toBe(false);
    expect(heldByTerminal(undefined)).toBe(false);
  });
});
