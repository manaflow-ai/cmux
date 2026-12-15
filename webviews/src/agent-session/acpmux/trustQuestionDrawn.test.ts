import { expect, test } from "bun:test";
import { trustQuestionDrawn, type FolderTrustAsk } from "./useFolderTrustAsk";

const open: FolderTrustAsk = { cwd: "/Users/me/.acpmux/agent-homes/chat-1", state: "ask" };
const idle = { held: false, refused: false, sendOff: false };

// Lucas 2026-12-10: a new chat drew "Claude Code can edit and run code in this chat's private folder"
// over its composer before anything was sent. The open question now waits for a prompt.
test("an open trust question draws only once a prompt was sent under it", () => {
  expect(trustQuestionDrawn(open, idle)).toBe(false);
  expect(trustQuestionDrawn(open, { ...idle, held: true })).toBe(true);
  expect(trustQuestionDrawn(open, { ...idle, refused: true })).toBe(true);
});

test("a question Send is off under always draws, so Send is never off with no question", () => {
  expect(trustQuestionDrawn(open, { ...idle, sendOff: true })).toBe(true);
});

test("remote, failed and Don't trust draw before any send; trusted and no question never draw", () => {
  expect(trustQuestionDrawn({ cwd: "/w", state: "remote" }, idle)).toBe(true);
  expect(trustQuestionDrawn({ cwd: "/w", state: "failed" }, idle)).toBe(true);
  expect(trustQuestionDrawn({ cwd: "/w", state: "decided", level: "untrusted" }, idle)).toBe(true);
  expect(trustQuestionDrawn({ cwd: "/w", state: "decided", level: "trusted" }, idle)).toBe(false);
  expect(trustQuestionDrawn(undefined, { held: true, refused: true, sendOff: true })).toBe(false);
});
