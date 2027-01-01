// A chat that did not start said "Couldn't start the chat. Try again." for refusals that no further
// try changes. Each code a start can end with (acpmux `start_refusal_codes.json`) is either worded
// here with what the person can do, or one a later start can get past.
import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import codes from "../../../../cmux-tui/crates/acpmux/src/start_refusal_codes.json";
import { translate } from "./i18n";
import { peerStartFailureText, startFailureCode, startFailureNotice, startFailureView } from "./startFailure";

const GENERIC = translate("chat.newFailed");
const RAW = "remote chain refused: exec /usr/bin/x failed (code 71)";
const refusal = (reason: string) => Object.assign(new Error(RAW), { code: -32000, reason });

let logged: string[] = [];
const consoleError = console.error;
beforeEach(() => {
  logged = [];
  console.error = (...args: unknown[]) => void logged.push(args.map(String).join(" "));
});
afterEach(() => {
  console.error = consoleError;
});

describe("a refusal no further try changes", () => {
  for (const code of codes.final) {
    test(`${code} has its own text, without "Try again", and its code in the log`, () => {
      for (const line of [
        peerStartFailureText(translate, refusal(code)),
        startFailureNotice(translate, undefined, refusal(code)) ?? "",
      ]) {
        expect(line).not.toBe("");
        expect(line).not.toBe(GENERIC);
        expect(line).not.toMatch(/try again/i);
        expect(line).not.toContain(RAW);
        expect(line).not.toContain(code);
      }
      expect(logged).toHaveLength(2);
      for (const entry of logged) expect(entry).toContain(`reason ${code}`);
    });
  }
});

test("a start that a later try can get past keeps the general sentence, and logs its code", () => {
  for (const code of ["peer_start_timeout", "daemon.restarting", "session_new.refused", "start.starter_changing"]) {
    expect(codes.retry).toContain(code);
    expect(peerStartFailureText(translate, refusal(code))).toBe(GENERIC);
    expect(logged.at(-1)).toContain(`reason ${code}`);
  }
});

test("a code is in one group only", () => {
  const all = [...codes.final, ...codes.retry, ...codes.elsewhere];
  expect(new Set(all).size).toBe(all.length);
});

test("a machine that refuses the chat says what the person can do", () => {
  expect(peerStartFailureText(translate, refusal("remote.sandbox_refused"))).toBe(
    "This machine can't start this chat yet. Start it on the machine itself, or use another machine.",
  );
});

test("a named agent's card says the same sentence, with the code under Details for Copy error", () => {
  const error = refusal("remote.sandbox_refused");
  const code = startFailureCode(error);
  expect(code).toBe("remote.sandbox_refused");
  expect(startFailureNotice(translate, "claude", error)).toBe(translate("startRefused.machine"));
  const view = startFailureView(translate, {
    harness: "claude",
    name: "Claude Code",
    error: RAW,
    code,
    cause: `${RAW} (code -32000, reason remote.sandbox_refused)`,
  });
  expect(view.sentence).toBe(translate("startRefused.machine"));
  expect(view.detail).toContain("reason remote.sandbox_refused");
});

test("the host's own sentence for another machine's refusal is kept", () => {
  const said = "devbox is a teammate's machine, so its owner starts chats there.";
  const error = Object.assign(new Error(said), { code: "agent_session.team_vm_blocked" });
  expect(peerStartFailureText(translate, error)).toBe(said);
});

test("a machine that is down is named", () => {
  const error = Object.assign(new Error("peer_unreachable: devbox (offline, last seen 3m ago)"), {
    reason: "peer_unreachable",
  });
  expect(peerStartFailureText(translate, error)).toContain("devbox");
});
