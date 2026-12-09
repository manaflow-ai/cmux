// cmux#65995: a chat's last turn failed "Claude Code is signed out or its sign-in expired". The person
// picked another harness's model (a held pick, forkHold.ts) and pressed Send: the send was meant to fork
// the chat onto that harness, but the composer gated Send on the chat it was leaving, whose sign-in
// read "signed out", so the message never went and the chat never forked. Send now waits on the sign-in
// of the harness the next message runs on.
import { expect, test } from "bun:test";
import { authBlocksSend, composerAuthQuery, readSessionAuth } from "./sessionAuth";

const chat = { sessionId: "chat-1", harness: "claude", cwd: "/repo" };

test("a started chat with nothing held asks about itself", () => {
  expect(composerAuthQuery({ ...chat, local: true })).toEqual({ sessionId: "chat-1" });
  expect(composerAuthQuery({ ...chat, next: "claude", local: true })).toEqual({ sessionId: "chat-1" });
  // A chat on another machine still asks about itself (its host answers through the peer link).
  expect(composerAuthQuery({ ...chat, local: false })).toEqual({ sessionId: "chat-1" });
});

test("a held pick of another harness asks about that harness, never the chat it leaves", () => {
  expect(composerAuthQuery({ ...chat, next: "codex", local: true })).toEqual({
    target: { harness: "codex", cwd: "/repo" },
  });
  // A launch profile of the same family is another harness: its own sign-in, not the chat's.
  expect(composerAuthQuery({ ...chat, harness: "claude-work", next: "claude", local: true })).toEqual({
    target: { harness: "claude", cwd: "/repo" },
  });
});

test("a chat off this Mac with a held pick asks nothing here: the fork's host answers for its start", () => {
  expect(composerAuthQuery({ ...chat, next: "codex", local: false })).toBeUndefined();
});

test("a folder that is not a path is never sent as the target's folder", () => {
  expect(composerAuthQuery({ ...chat, cwd: "~", next: "codex", local: true })).toEqual({
    target: { harness: "codex" },
  });
});

test("a chat with no session asks about the harness its composer shows, on this Mac only", () => {
  expect(composerAuthQuery({ harness: "codex", cwd: "/repo", local: true })).toEqual({
    target: { harness: "codex", cwd: "/repo" },
  });
  expect(composerAuthQuery({ harness: "codex", local: false })).toBeUndefined();
  expect(composerAuthQuery({ local: true })).toBeUndefined();
});

test("a chat with no session shows no verdict for a harness the picker only guessed", () => {
  expect(composerAuthQuery({ harness: "claude", harnessReported: false, local: true })).toBeUndefined();
  expect(composerAuthQuery({ harness: "claude", harnessReported: true, local: true })).toEqual({
    target: { harness: "claude" },
  });
});

test("the signed-out chat's answer no longer blocks the send that switches away from it", () => {
  const signedOut = readSessionAuth({ state: "signedOut", source: "turn", evidenceAt: 1, harness: "claude" });
  // Before: the query stayed on the chat, whose answer blocks Send.
  expect(authBlocksSend(signedOut)).toBe(true);
  // Now: the held pick's harness is asked; its answer (here, signed in) decides.
  const query = composerAuthQuery({ ...chat, next: "codex", local: true });
  expect(query && "target" in query ? query.target.harness : undefined).toBe("codex");
  const ready = readSessionAuth({ state: "ready", source: "authCheck", evidenceAt: 2, harness: "codex" });
  expect(authBlocksSend(ready)).toBe(false);
});
