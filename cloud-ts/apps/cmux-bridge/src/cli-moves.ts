import { CloudClient } from "@cloud-ts/client";
import { AcpmuxSocket, socketPath } from "./acpmux.ts";
import { accountAuth } from "./auth.ts";
import { optionsFromEnv } from "./config.ts";
import { localAgents } from "./extras.ts";
import { GithubLogin } from "./github.ts";
import { hostIdOf } from "./host.ts";
import { commandLogin, envLogin, firstLogin, loginMayGoTo } from "./model-login.ts";
import { AutoCloud, type MoveDeps, MoveRegistry, failureOf, movePaths, place } from "./moves.ts";
import { SessionStore } from "./state.ts";

// The move commands of `cmux-cloud-v2`, for a terminal, a script, an agent, or the app at
// sleep and wake. They do what the composer page asks of the bridge (extras.ts), through the
// same code, and talk to cmux's agent daemon on its socket to stop and resume local chats.
//
//   cmux-cloud-v2 move --session CHAT --on cloud|local|auto [--force] [--interrupt] [--json]
//   cmux-cloud-v2 presence --state sleeping|awake [--json]     one AutoCloud hand-off, now
//   cmux-cloud-v2 auto                                         the AutoCloud loop, until stopped
//   cmux-cloud-v2 github --session CHAT [status|connect|carry|forget|device] [--json]
//
// CHAT is a chat of the agent daemon (a local chat to move, or the Cloud chat that shows a
// moved one), a Cloud v2 thread, or a moved chat's id. Settings come from the environment the
// harness profile sets (CMUX_CLOUD_V2_URL, ..._TOKEN, ..._STATE); --socket names the daemon's socket.

type Flags = Record<string, string | true>;
type Env = Record<string, string | undefined>;

/**
 * The client of these commands, signed in as the bridge is: a fixed token, else the account's token command (the
 * signed-in app's `cmux auth token`). Without the command a move from a terminal had no bearer on any account that
 * signs in through the app, and was answered "sign in to cmux".
 */
export function moveClient(env: Env, url?: string): CloudClient {
  const o = optionsFromEnv({ ...env, ...(url ? { CMUX_CLOUD_V2_URL: url } : {}) });
  const opts = { baseUrl: o.baseUrl, token: o.token, team: o.team, space: o.space };
  accountAuth(opts, o.tokenCommand);
  return new CloudClient(opts);
}

function deps(f: Flags, env: Env): MoveDeps & { store: SessionStore } {
  const o = optionsFromEnv({ ...env, ...(typeof f.url === "string" ? { CMUX_CLOUD_V2_URL: f.url } : {}) });
  const client = moveClient(env, typeof f.url === "string" ? f.url : undefined);
  return {
    client,
    registry: new MoveRegistry(movePaths(o.statePath).registry),
    store: new SessionStore(o.statePath),
    local: new AcpmuxSocket(typeof f.socket === "string" ? f.socket : socketPath(env), localAgents(env)),
    hostId: hostIdOf(env),
    home: (typeof f.home === "string" ? f.home : env.CMUX_CLOUD_V2_HARNESS_HOME) || undefined,
    size: o.size,
    // A command has no pipe to the daemon's connections: the login is what CMUX_CLOUD_V2_CREDENTIALS_COMMAND prints,
    // else the one this process runs on, as `cloud start-chat` sends it. Never to a backend it may not go to.
    login: async (_key, agent, model) => {
      if (!loginMayGoTo(o.baseUrl)) return undefined;
      const login = await firstLogin([...(o.credentialsCommand ? [commandLogin(o.credentialsCommand)] : []), envLogin(env)])(agent, model);
      return login ? { env: login.env, ...(login.expiresAt ? { expiresAt: login.expiresAt } : {}) } : undefined;
    },
    log: (line) => process.stderr.write(`${line}\n`),
  };
}

const print = (f: Flags, value: unknown, words: string) => console.log(f.json === true ? JSON.stringify(value) : words);

/** Runs one of the commands above; answers the process exit code. */
export async function moveCommand(cmd: string, f: Flags, env: Env = process.env): Promise<number> {
  const d = deps(f, env);
  try {
    if (cmd === "move") {
      const on = f.on;
      if (typeof f.session !== "string" || (on !== "cloud" && on !== "local" && on !== "auto")) {
        console.error("usage: cmux-cloud-v2 move --session CHAT --on cloud|local|auto [--force] [--interrupt] [--json]");
        return 2;
      }
      const r = await place(d, f.session, on, { force: f.force === true, interrupt: f.interrupt === true });
      print(f, r, r.status === "already" ? `already ${r.place === "cloud" ? "in Cloud" : "on this computer"}` : r.status === "set" ? `set to ${r.policy}` : `moved to ${r.place === "cloud" ? "Cloud" : "this computer"}`);
      return 0;
    }
    if (cmd === "presence") {
      const state = f.state;
      if (state !== "sleeping" && state !== "awake") {
        console.error("usage: cmux-cloud-v2 presence --state sleeping|awake [--json]");
        return 2;
      }
      const done = await new AutoCloud(d).tick(state);
      print(f, { state, actions: done }, done.length ? done.map((a) => `${a.action} ${a.chatId}${a.error ? `: ${a.error}` : ""}`).join("\n") : "nothing to do");
      return done.some((a) => a.error) ? 1 : 0;
    }
    if (cmd === "auto") {
      new AutoCloud(d, { lockPath: movePaths(optionsFromEnv(env).statePath).lock, renewMs: Number(env.CMUX_CLOUD_V2_AUTO_RENEW_MS) || undefined }).run();
      await new Promise(() => {});
    }
    if (cmd === "github") {
      const chat = typeof f.session === "string" ? f.session : "";
      const threadId = chat.startsWith("th_") ? chat : (d.store.get(chat)?.threadId ?? d.registry.find(chat)?.threadId);
      if (!threadId) {
        console.error("usage: cmux-cloud-v2 github --session CHAT [status|connect|carry|forget|device] [--json]  (a chat that has started)");
        return 2;
      }
      const gh = new GithubLogin(d.client, env);
      if (f.device === true) {
        // GitHub's device sign-in: show the code, then wait for the person (at most the code's life).
        let m = await gh.device(threadId);
        console.error(`open ${m.device!.verificationUri} and enter ${m.device!.userCode}`);
        while (m.device?.state === "pending") {
          await Bun.sleep(5_000);
          m = await gh.status(threadId);
        }
        print(f, m, `device sign-in: ${m.device?.state}${m.user ? ` (${m.user})` : ""}`);
        return m.device?.state === "done" ? 0 : 1;
      }
      const m = f.connect === true ? await gh.connect(threadId) : f.carry === true ? await gh.carry(threadId) : f.forget === true ? await gh.forget(threadId) : await gh.status(threadId);
      print(f, m, [`login: ${m.login}${m.user ? ` (${m.user})` : ""}`, `repo: ${m.repo ?? "none"}`, m.needs ? `needs: ${m.needs}` : `credential: ${m.source ?? "none"}`, ...(m.connectUrl ? [`open: ${m.connectUrl}`] : [])].join("\n"));
      return 0;
    }
    return 2;
  } catch (e) {
    const failure = failureOf(e);
    if (f.json === true) console.log(JSON.stringify({ error: failure }));
    else console.error(`${failure.message}${failure.files?.length ? `\n${failure.files.join("\n")}` : ""}`);
    return 1;
  } finally {
    d.local.close();
  }
}
