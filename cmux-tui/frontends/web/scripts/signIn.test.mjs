import { mkdtempSync, readFileSync, statSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { beforeEach, describe, expect, it } from "vitest";
import { SignIn, cmuxUser, cookies } from "./signIn.mjs";

const OWNER = "11111111-aaaa";
const PROJECT = "project";
let file, calls, answers, time;

/** cmux and Stack: a code goes to the owner's mail, and works once with the nonce of its own request. */
const call = async (url, { method, headers, body }) => {
  const path = url.replace("https://stack.test/api/v1", "");
  calls.push({ path, method, headers, body: body && JSON.parse(body) });
  const json = (data, status = 200) => ({ ok: status < 300, status, json: async () => data });
  if (answers.down) throw new Error("no network");
  switch (path) {
    case "https://cmux.test/config":
      return json({
        auth: {
          apiUrl: answers.api ?? "https://stack.test/api/v1",
          projectId: PROJECT,
          publishableClientKey: "public",
        },
      });
    case "/auth/otp/send-sign-in-code":
      if (answers.send) return json({}, answers.send);
      answers.nonce = `Nonce${calls.length}`;
      return json({ nonce: answers.nonce });
    case "/auth/otp/sign-in":
      if (answers.sign) return json({}, answers.sign);
      if (JSON.parse(body).code !== `ab12cd${answers.nonce}`) return json({ code: "VERIFICATION_CODE_NOT_FOUND" }, 404);
      return json({ refresh_token: "refresh-secret", access_token: "x" });
    case "/auth/sessions/current/refresh":
      return json({ access_token: "access-secret" });
    case "/users/me":
      return json({ id: answers.user, is_anonymous: answers.anonymous ?? false, is_restricted: answers.restricted });
    case "/auth/sessions/current":
      return json({});
  }
  throw new Error(`unexpected ${path}`);
};
const make = () =>
  new SignIn({
    account: cmuxUser(PROJECT, OWNER),
    email: "owner@example.com",
    file,
    call,
    now: () => time,
    config: "https://cmux.test/config",
  });
const sent = (cookie) => cookie.split(";")[0];

beforeEach(() => {
  file = join(mkdtempSync(join(tmpdir(), "sign-in-")), "sign-ins");
  calls = [];
  answers = { user: OWNER };
  time = 1_000_000;
});

async function signedIn(signIn, device = "phone") {
  const { cookie } = await signIn.start(device);
  return signIn.finish(sent(cookie), device, "AB12CD");
}

describe("the sign-in", () => {
  it("lets the owner in with the emailed code, and keeps no cmux token", async () => {
    const signIn = make();
    const started = await signIn.start("phone");
    expect(started).toEqual({ state: "code", cookie: expect.any(String) });
    expect(started.cookie).toMatch(/^__Host-cmux-web-pending=[\w-]{43}; Path=\/; Secure; HttpOnly; SameSite=Lax/);
    expect(signIn.waiting(sent(started.cookie), "phone")).toBe(true);
    const done = await signIn.finish(sent(started.cookie), "phone", " AB1-2CD\n");
    expect(done.state).toBe("done");
    expect(signIn.find(sent(done.cookie), "phone")).toBeTruthy();
    expect(calls.at(-1)).toMatchObject({ path: "/auth/sessions/current", method: "DELETE" });
    const kept = readFileSync(file, "utf8");
    for (const secret of ["refresh-secret", "access-secret", sent(done.cookie).split("=")[1]])
      expect(kept).not.toContain(secret);
    expect(statSync(file).mode & 0o077).toBe(0);
    // The code works once.
    expect(await signIn.finish(sent(started.cookie), "phone", "ab12cd")).toEqual({ state: "ended" });
    expect(signIn.waiting(sent(started.cookie), "phone")).toBe(false);
  });
  it("emails only the address that was named", async () => {
    await make().start("phone");
    expect(calls.at(-1).body).toEqual({
      email: "owner@example.com",
      callback_url: "https://cmux.com/handler/magic-link-callback",
    });
  });
  it("gives a code's worth to nobody but the browser that asked for it", async () => {
    // Someone else asks for a code, and the owner types it into their own page: neither gets in.
    const signIn = make();
    const thief = await signIn.start("thief");
    const owner = await signIn.start("phone");
    expect((await signIn.finish(sent(owner.cookie), "phone", "zz99zz")).state).toBe("wrong");
    expect((await signIn.finish(sent(thief.cookie), "thief", "ab12cd")).state).toBe("wrong");
    expect((await signIn.finish(sent(owner.cookie), "phone", "ab12cd")).state).toBe("done");
    expect(signIn.find(sent(thief.cookie), "thief")).toBeNull();
  });
  it("refuses every other account, and ends its session too", async () => {
    for (const other of [
      { user: "someone-else" },
      { user: OWNER, anonymous: true },
      { user: OWNER, restricted: true },
      { user: undefined },
    ]) {
      answers = other;
      calls = [];
      expect(await signedIn(make())).toEqual({ state: "ended" });
      expect(calls.at(-1).method).toBe("DELETE");
    }
  });
  it("answers only the browser and the device that asked", async () => {
    const signIn = make();
    const { cookie } = await signIn.start("phone");
    for (const [header, device] of [
      [sent(cookie), "laptop"],
      ["", "phone"],
      [`__Host-cmux-web-pending=${"x".repeat(43)}`, "phone"],
    ]) {
      expect(signIn.waiting(header, device)).toBe(false);
      expect(await signIn.finish(header, device, "ab12cd")).toEqual({ state: "ended" });
    }
    expect((await signIn.finish(sent(cookie), "phone", "ab12cd")).state).toBe("done");
  });
  it("allows five guesses, also when they come at once", async () => {
    const signIn = make();
    const { cookie } = await signIn.start("phone");
    const states = [];
    for (let i = 0; i < 6; i++) states.push((await signIn.finish(sent(cookie), "phone", `bad${i}00`)).state);
    expect(states).toEqual(["wrong", "wrong", "wrong", "wrong", "ended", "ended"]);
    expect((await signIn.finish(sent(cookie), "phone", "ab12cd")).state).toBe("ended");
    const again = await signIn.start("phone");
    calls = [];
    await Promise.all(Array.from({ length: 50 }, (_, i) => signIn.finish(sent(again.cookie), "phone", `bad${i}00`)));
    expect(calls.filter(({ path }) => path === "/auth/otp/sign-in")).toHaveLength(1);
  });
  it("sends no odd text on, and one session for two answers at once", async () => {
    const signIn = make();
    const { cookie } = await signIn.start("phone");
    calls = [];
    for (const odd of ["", null, "a", "x".repeat(13), 'ab"12', "ab12c\u00e9", {}])
      expect((await signIn.finish(sent(cookie), "phone", odd)).state).toBe("wrong");
    expect(calls).toEqual([]);
    const both = await Promise.all([1, 2].map(() => signIn.finish(sent(cookie), "phone", "ab12cd")));
    expect(both.map(({ state }) => state).sort()).toEqual(["done", "failed"]);
  });
  it("lasts through an outage, but not past 15 minutes", async () => {
    const signIn = make();
    const { cookie } = await signIn.start("phone");
    answers.sign = 503;
    expect((await signIn.finish(sent(cookie), "phone", "ab12cd")).state).toBe("failed");
    answers.sign = 0;
    expect((await signIn.finish(sent(cookie), "phone", "ab12cd")).state).toBe("done");
    const late = await signIn.start("phone");
    time += 16 * 60_000;
    expect((await signIn.finish(sent(late.cookie), "phone", "ab12cd")).state).toBe("ended");
  });
  it("limits the emails, and one device cannot use up the owner's", async () => {
    const signIn = make();
    const each = async (device) =>
      (await Promise.all([1, 2, 3, 4].map(() => signIn.start(device)))).map((r) => r.state);
    expect(await each("thief")).toEqual(["code", "code", "code", "busy"]);
    expect((await signIn.start("phone")).state).toBe("code");
    for (const device of ["b", "c", "d"]) await each(device);
    expect((await signIn.start("phone")).state).toBe("busy");
    expect(calls.filter(({ path }) => path === "/auth/otp/send-sign-in-code")).toHaveLength(12);
    time += 16 * 60_000;
    expect((await signIn.start("thief")).state).toBe("code");
  });
  it("says so when cmux does not answer, and talks to https only", async () => {
    for (const bad of [{ down: true }, { send: 500 }, { send: 429 }, { api: "http://stack.test/api/v1" }]) {
      answers = bad;
      expect(await make().start("phone")).toEqual({ state: "failed" });
    }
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
    expect(new SignIn({ account: "user_other", email: "o@example.com", file, call }).find(cookie, "phone")).toBeNull();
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
