import { mkdtempSync, readFileSync, statSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { beforeEach, describe, expect, it } from "vitest";
import { SignIn, cmuxUser, cookies } from "./signIn.mjs";

const OWNER = "11111111-aaaa";
const PROJECT = "project";
let file, calls, answers, time;

/** cmux and Stack: a link that is confirmed as `answers.user` once `answers.confirmed` is set. */
const call = async (url, { method, headers, body }) => {
  const path = url.replace("https://stack.test/api/v1", "");
  calls.push({ path, method, headers, body });
  const json = (data, status = 200) => ({ ok: status < 300, status, json: async () => data });
  if (answers.down) throw new Error("no network");
  switch (path) {
    case "https://cmux.test/config":
      return json({
        auth: {
          apiUrl: "https://stack.test/api/v1",
          projectId: PROJECT,
          publishableClientKey: "public",
          confirmUrl: answers.confirmUrl ?? "https://cmux.test/confirm",
        },
      });
    case "/auth/cli":
      return json({ polling_code: "poll-code", login_code: "login code" });
    case "/auth/cli/poll":
      if (answers.poll) return json({}, answers.poll);
      return json(answers.confirmed ? { status: "success", refresh_token: "refresh-secret" } : { status: "waiting" });
    case "/auth/sessions/current/refresh":
      return json({ access_token: "access-secret" });
    case "/users/me":
      return json({ id: answers.user, is_anonymous: answers.anonymous ?? false });
    case "/auth/sessions/current":
      return json({});
  }
  throw new Error(`unexpected ${path}`);
};
const make = () =>
  new SignIn({ account: cmuxUser(PROJECT, OWNER), file, call, now: () => time, config: "https://cmux.test/config" });
const sent = (cookie) => cookie.split(";")[0];

beforeEach(() => {
  file = join(mkdtempSync(join(tmpdir(), "sign-in-")), "sign-ins");
  calls = [];
  answers = { user: OWNER };
  time = 1_000_000;
});

async function signedIn(signIn, device = "phone") {
  const { cookie } = await signIn.start(device);
  answers.confirmed = true;
  return signIn.poll(sent(cookie), device);
}

describe("the sign-in", () => {
  it("lets the owner in after they confirm, and keeps no cmux token", async () => {
    const signIn = make();
    const started = await signIn.start("phone");
    expect(started.link).toBe("https://cmux.test/confirm?login_code=login+code");
    expect(started.cookie).toMatch(/^__Host-cmux-web-pending=[\w-]{43}; Path=\/; Secure; HttpOnly; SameSite=Lax/);
    expect(await signIn.poll(sent(started.cookie), "phone")).toEqual({ state: "waiting" });
    answers.confirmed = true;
    const done = await signIn.poll(sent(started.cookie), "phone");
    expect(done.state).toBe("done");
    expect(signIn.find(sent(done.cookie), "phone")).toBeTruthy();
    expect(calls.at(-1)).toMatchObject({ path: "/auth/sessions/current", method: "DELETE" });
    const kept = readFileSync(file, "utf8");
    for (const secret of ["refresh-secret", "access-secret", sent(done.cookie).split("=")[1]])
      expect(kept).not.toContain(secret);
    expect(statSync(file).mode & 0o077).toBe(0);
    // The code works once.
    expect(await signIn.poll(sent(started.cookie), "phone")).toEqual({ state: "ended" });
  });
  it("refuses every other account, and ends its session too", async () => {
    for (const other of [{ user: "someone-else" }, { user: OWNER, anonymous: true }, { user: undefined }]) {
      answers = other;
      calls = [];
      const result = await signedIn(make());
      expect(["other", "failed"]).toContain(result.state);
      expect(result.cookie).toBeUndefined();
      expect(calls.at(-1).method).toBe("DELETE");
    }
  });
  it("answers only the browser and the device that asked", async () => {
    const signIn = make();
    const { cookie } = await signIn.start("phone");
    answers.confirmed = true;
    expect(await signIn.poll(sent(cookie), "laptop")).toEqual({ state: "ended" });
    expect(await signIn.poll("", "phone")).toEqual({ state: "ended" });
    expect(await signIn.poll(`__Host-cmux-web-pending=${"x".repeat(43)}`, "phone")).toEqual({ state: "ended" });
    expect((await signIn.poll(sent(cookie), "phone")).state).toBe("done");
  });
  it("makes one session when two answers are asked for at once", async () => {
    const signIn = make();
    const { cookie } = await signIn.start("phone");
    answers.confirmed = true;
    const both = await Promise.all([signIn.poll(sent(cookie), "phone"), signIn.poll(sent(cookie), "phone")]);
    expect(both.map(({ state }) => state).sort()).toEqual(["done", "waiting"]);
  });
  it("waits through an outage, and ends with the code", async () => {
    const signIn = make();
    const { cookie } = await signIn.start("phone");
    answers.poll = 503;
    expect((await signIn.poll(sent(cookie), "phone")).state).toBe("waiting");
    answers.down = true;
    expect((await signIn.poll(sent(cookie), "phone")).state).toBe("waiting");
    answers = { user: OWNER, poll: 400 };
    expect((await signIn.poll(sent(cookie), "phone")).state).toBe("ended");
    const late = await signIn.start("phone");
    time += 16 * 60_000;
    answers = { user: OWNER, confirmed: true };
    expect((await signIn.poll(sent(late.cookie), "phone")).state).toBe("ended");
  });
  it("opens only an https page, and does not pile up", async () => {
    answers.confirmUrl = "javascript:alert(1)";
    expect(await make().start("phone")).toEqual({ state: "failed" });
    delete answers.confirmUrl;
    const signIn = make();
    const all = await Promise.all(Array.from({ length: 25 }, () => signIn.start("phone")));
    expect(all.filter(({ state }) => state === "busy")).toHaveLength(5);
    time += 16 * 60_000;
    expect((await signIn.start("phone")).state).toBe("waiting");
  });
});

describe("a session", () => {
  it("is good on its own device only, until it ends", async () => {
    const signIn = make();
    const cookie = sent((await signedIn(signIn)).cookie);
    expect(signIn.find(cookie, "laptop")).toBeNull();
    const id = signIn.find(cookie, "phone");
    // A restart keeps it, for this account only.
    expect(make().find(cookie, "phone")).toBe(id);
    expect(new SignIn({ account: "user_other", file, call }).find(cookie, "phone")).toBeNull();
    time += 8 * 24 * 3600_000;
    expect(signIn.find(cookie, "phone")).toBeNull();
    expect(signIn.alive(id)).toBe(false);
  });
  it("is over after Sign Out, also after a restart", async () => {
    const signIn = make();
    const cookie = sent((await signedIn(signIn)).cookie);
    expect(signIn.end(cookie, "laptop").id).toBeNull();
    expect(signIn.end(cookie, "phone")).toMatchObject({ cookie: expect.stringContaining("Max-Age=0") });
    expect(signIn.find(cookie, "phone")).toBeNull();
    expect(make().find(cookie, "phone")).toBeNull();
  });
});

it("reads only well-formed cookies of the right name", () => {
  const good = "a".repeat(43);
  expect(cookies(`x=1; name=${good}; name=short; other=${good}`, "name")).toEqual([good]);
  expect(cookies(null, "name")).toEqual([]);
});
