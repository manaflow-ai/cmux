// Leo 2026-12-12: "eliminate the sometimes a harness showing as unavailable bug". Both pickers read
// a harness's status through harnessStatus.ts: the column picker and the full picker's rail say the
// same thing for a harness acpmux is retrying, a missing one and a stale one.
import { expect, test } from "bun:test";
import { columnStatusNote, harnessStatus, type HarnessStatusFacts, railStatusNote } from "./harnessStatus";

const texts = { notInstalled: "Not installed", unavailable: "Unavailable", checking: "Checking…" };
const plain: HarnessStatusFacts = { missing: false, unavailable: false, launchSetup: false };

test("a harness being retried reads Checking in both pickers", () => {
  const status = harnessStatus({ ...plain, checking: true });
  expect(status).toBe("checking");
  expect(columnStatusNote(status, texts)).toBe("Checking…");
  expect(railStatusNote(status, undefined, texts)).toBe("Checking…");
});

test("both pickers render the same status for every case they both label", () => {
  const cases: HarnessStatusFacts[] = [
    plain,
    { ...plain, checking: true },
    { ...plain, missing: true, checking: true },
    { ...plain, unavailable: true, launchSetup: true, checking: true },
  ];
  for (const facts of cases) {
    const status = harnessStatus(facts);
    expect([facts, columnStatusNote(status, texts)]).toEqual([facts, railStatusNote(status, undefined, texts)]);
  }
});

test("a sign-in, a missing CLI and a stale probe outrank Checking", () => {
  expect(harnessStatus({ ...plain, checking: true, signInNote: "Sign in" })).toBe("signIn");
  expect(harnessStatus({ ...plain, checking: true, missing: true })).toBe("notInstalled");
  expect(harnessStatus({ ...plain, checking: true, unavailable: true })).toBe("unavailable");
  expect(harnessStatus({ ...plain, checking: true, unavailable: true, launchSetup: true })).toBeUndefined();
});
