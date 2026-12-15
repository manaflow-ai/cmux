// A Log In opens the harness's login in a terminal beside the composer, and the picker must follow it
// on its own: the person ran GitHub Copilot (OpenCode)'s `opencode auth login --provider
// github-copilot` to "Login successful", and the picker still read Signed out with no models until
// the pane next took focus (Austin, 2026-12-14: "it takes some time for it to figure out that we are
// logged in ... we need to fix this so that the models are populated"). The terminal is a split in
// the same window, so the focus recheck the pane relied on may never come.
import { expect, test } from "bun:test";
import type { HarnessHealth } from "../src/agent-session/acpmux/harnessHealthNoticeModel";
import { watchLogin } from "../src/agent-session/acpmux/loginWatch";

const row = (id: string, auth: HarnessHealth["auth"]): HarnessHealth =>
  ({ id, auth, verdict: auth === "signedIn" ? "ready" : "installed-signed-out" }) as HarnessHealth;

const tick = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));

test("a login is checked again until the harness reads signed in, then the picker re-reads at once", async () => {
  const answers: HarnessHealth["auth"][] = ["signedOut", "signedOut", "signedIn"];
  const asked: string[] = [];
  const done: string[] = [];
  watchLogin("github-copilot", {
    check: async (id) => {
      asked.push(id);
      return row(id, answers.shift() ?? "signedIn");
    },
    signedIn: (id) => done.push(id),
    pollMs: 5,
    waitMs: 1000,
  });
  await tick(80);
  expect(asked).toEqual(["github-copilot", "github-copilot", "github-copilot"]);
  expect(done).toEqual(["github-copilot"]);
});

test("a harness whose health never names its login is signed in once it lists models", async () => {
  // GitHub Copilot (OpenCode): its health row reads auth unknown signed in or not (this Mac,
  // 2026-12-14), and its Signed out came from listing no models; a login is seen as models arriving.
  let looks = 0;
  const done: string[] = [];
  watchLogin("github-copilot", {
    check: async (id) => {
      looks += 1;
      return row(id, "unknown");
    },
    listed: () => looks >= 2,
    signedIn: (id) => done.push(id),
    pollMs: 5,
    waitMs: 1000,
  });
  await tick(80);
  expect(looks).toBe(2);
  expect(done).toEqual(["github-copilot"]);
});

test("the watch gives up after its bound, and a second Log In for the harness replaces the first", async () => {
  let checks = 0;
  const done: string[] = [];
  const deps = {
    check: async (id: string) => {
      checks += 1;
      return row(id, "signedOut");
    },
    signedIn: (id: string) => done.push(id),
    pollMs: 5,
    waitMs: 30,
  };
  watchLogin("kiro", deps);
  watchLogin("kiro", deps);
  await tick(120);
  const settled = checks;
  await tick(40);
  expect(checks).toBe(settled);
  // One watch at a time: two Log In clicks never double the checks.
  expect(settled).toBeLessThanOrEqual(8);
  expect(done).toEqual([]);
});

test("an unanswered check is no sign-in, and a cancelled watch stops checking", async () => {
  let checks = 0;
  const done: string[] = [];
  const stop = watchLogin("cursor", {
    check: async () => {
      checks += 1;
      return undefined;
    },
    signedIn: (id) => done.push(id),
    pollMs: 5,
    waitMs: 1000,
  });
  await tick(30);
  stop();
  const stopped = checks;
  await tick(40);
  expect(checks).toBe(stopped);
  expect(done).toEqual([]);
});
