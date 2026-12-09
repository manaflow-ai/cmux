import { afterAll, describe, expect, test } from "bun:test";
import { chmodSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { CloudClient } from "@cloud-ts/client";
import { GithubLogin, gitIdentity } from "../apps/cmux-bridge/src/github.ts";
import { removeDir, tempDir } from "./tmp.ts";

// This computer's git identity rides with every Cloud start (cmux-bridge github.ts `gitIdentity`): read from the
// global git config only, sent with or without a GitHub login, and again when it changed.

const dir = tempDir("bridge-ident");
afterAll(() => removeDir(dir));

/** A home with a global git config, and a `gh` that has no login. */
function computer(name: string | null, email: string | null) {
  const home = join(dir, `home-${Math.random().toString(36).slice(2)}`);
  Bun.spawnSync(["mkdir", "-p", home]);
  const cfg = join(home, ".gitconfig");
  writeFileSync(cfg, "");
  if (name) Bun.spawnSync(["git", "config", "--file", cfg, "user.name", name]);
  if (email) Bun.spawnSync(["git", "config", "--file", cfg, "user.email", email]);
  // What must never travel.
  Bun.spawnSync(["git", "config", "--file", cfg, "user.signingkey", "ABCDEF"]);
  Bun.spawnSync(["git", "config", "--file", cfg, "commit.gpgsign", "true"]);
  const gh = join(home, "gh");
  writeFileSync(gh, "#!/bin/sh\nexit 1\n");
  chmodSync(gh, 0o755);
  const env = { PATH: process.env.PATH, HOME: home, GIT_CONFIG_NOSYSTEM: "1", CMUX_CLOUD_V2_GH: gh, CMUX_CLOUD_V2_GITHUB_LOGIN: "on" } as Record<string, string | undefined>;
  return { home, cfg, env };
}

describe("the git identity of this computer", () => {
  test("is the global user.name and user.email, and nothing else of the config", () => {
    const c = computer("Ada Lovelace", "ada@example.test");
    expect(gitIdentity(c.env)).toEqual({ name: "Ada Lovelace", email: "ada@example.test" });
    expect(JSON.stringify(new GithubLogin({} as CloudClient, c.env).startFields())).not.toMatch(/ABCDEF|gpgsign|signingkey/);
    expect(gitIdentity(computer("Only Name", null).env)).toEqual({ name: "Only Name" });
    expect(gitIdentity(computer(null, null).env)).toBeUndefined();
    expect(gitIdentity({ ...c.env, CMUX_CLOUD_V2_GIT_IDENTITY: "off" })).toBeUndefined();
  });

  test("goes with a start that carries no login, and with one whose setting is off", () => {
    const c = computer("Ada Lovelace", "ada@example.test");
    expect(new GithubLogin({} as CloudClient, c.env).startFields()).toEqual({ github: { login: "none", identity: { name: "Ada Lovelace", email: "ada@example.test" } } });
    expect(new GithubLogin({} as CloudClient, { ...c.env, CMUX_CLOUD_V2_GITHUB_LOGIN: "off" }).startFields()).toEqual({
      github: { login: "not_carried", identity: { name: "Ada Lovelace", email: "ada@example.test" } },
    });
    expect(new GithubLogin({} as CloudClient, computer(null, null).env).startFields()).toEqual({ github: { login: "none" } });
  });

  test("is sent again before a prompt only when it changed here, or when this process has not sent it", async () => {
    const c = computer("Ada Lovelace", "ada@example.test");
    const calls: { method: string; path: string; body: unknown }[] = [];
    const client = {
      call: async (method: string, path: string, body?: unknown) => {
        calls.push({ method, path, body });
        return { githubLogin: "none", githubUser: null, repo: null, source: null, needs: null };
      },
    } as unknown as CloudClient;
    const login = new GithubLogin(client, c.env);
    const fields = login.startFields();
    login.started("th_1", fields);
    await login.refresh("th_1");
    expect(calls).toEqual([]); // the start had it
    Bun.spawnSync(["git", "config", "--file", c.cfg, "user.email", "ada@new.test"]);
    await login.refresh("th_1");
    expect(calls).toEqual([{ method: "PUT", path: "/v1/github/threads/th_1/login", body: { identity: { name: "Ada Lovelace", email: "ada@new.test" } } }]);
    await login.refresh("th_1");
    expect(calls.length).toBe(1);
    // A thread this process did not start (a reopened chat): sent once.
    await login.refresh("th_2");
    await login.refresh("th_2");
    expect(calls.filter((x) => x.path.includes("th_2")).length).toBe(1);
  });
});
