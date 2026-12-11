import { createVerify, generateKeyPairSync } from "node:crypto";

// A fake GitHub (the App API, a person's token, the OAuth exchange) for the github feature's
// tests and the cmux bridge's: no test touches the network.

export const API = "https://api.github.test";
export const WEB = "https://github.test";
export const MIN = 60_000;

// GitHub hands out PKCS#1 keys, so the fake App has one too.
export const keys = generateKeyPairSync("rsa", { modulusLength: 2048 });
export const PKCS1_PEM = keys.privateKey.export({ type: "pkcs1", format: "pem" }) as string;

export type FakeInstallation = { account: string; type: "User" | "Organization"; repos: string[]; selection?: "all" | "selected" };

export function fakeGithub(clock: () => number) {
  const installations = new Map<number, FakeInstallation>([
    [101, { account: "acme", type: "Organization", repos: ["app", "lib", "short", ...Array.from({ length: 120 }, (_, i) => `svc-${i}`)], selection: "all" }],
    [202, { account: "octocat", type: "User", repos: ["dotfiles"] }],
  ]);
  // The person's own tokens, and what each can do.
  const people = new Map<string, { login: string; repos: Record<string, "push" | "pull"> }>([
    ["ghp_person", { login: "octocat", repos: { "acme/app": "push", "acme/lib": "pull", "elsewhere/readonly": "pull", "elsewhere/mine": "push" } }],
    ["ghu_person", { login: "octocat", repos: {} }],
  ]);
  const minted = new Map<string, { installation: number; repos: string[] | null; permissions?: Record<string, string> }>();
  const mintedRequests: { installation: number; repos: string[] | null; permissions?: Record<string, string> }[] = [];
  const calls: string[] = [];
  let n = 0;
  // GitHub's device sign-in: pending until the test approves (or denies) it.
  const device = { state: "pending" as "pending" | "approved" | "denied", token: "ghp_person" };

  const appAuth = (h: Headers) => {
    const [head, payload, sig] = (h.get("authorization") ?? "").replace("Bearer ", "").split(".");
    if (!head || !payload || !sig) return false;
    const ok = createVerify("RSA-SHA256").update(`${head}.${payload}`).verify(keys.publicKey, Buffer.from(sig, "base64url"));
    const p = JSON.parse(Buffer.from(payload, "base64url").toString()) as { iss: string; exp: number; iat: number };
    return ok && p.iss === "4242" && p.exp * 1000 > clock() && p.exp - p.iat <= 600;
  };
  const j = (body: unknown, status = 200) => Response.json(body, { status });

  async function fetchFake(input: string, init?: RequestInit): Promise<Response> {
    const url = new URL(input);
    const method = init?.method ?? "GET";
    const h = new Headers(init?.headers);
    const bearer = (h.get("authorization") ?? "").replace("Bearer ", "");
    const body = init?.body ? (JSON.parse(init.body as string) as Record<string, unknown>) : {};
    calls.push(`${method} ${url.pathname}`);
    if (url.origin === WEB && url.pathname === "/login/device/code") {
      return body.client_id === "Iv1.client" ? j({ device_code: "dc_1", user_code: "WDJB-MJHT", verification_uri: `${WEB}/login/device`, expires_in: 900, interval: 5 }) : j({ error: "unauthorized_client" });
    }
    if (url.origin === WEB && url.pathname === "/login/oauth/access_token" && body.grant_type === "urn:ietf:params:oauth:grant-type:device_code") {
      if (body.client_id !== "Iv1.client" || body.device_code !== "dc_1") return j({ error: "incorrect_device_code" });
      return device.state === "approved" ? j({ access_token: device.token, token_type: "bearer" }) : j({ error: device.state === "denied" ? "access_denied" : "authorization_pending" });
    }
    if ((url.origin === WEB || url.hostname === "127.0.0.1") && url.pathname === "/login/oauth/access_token") {
      if (body.client_id === "Iv1.client" && body.client_secret === "shh") {
        if (body.code === "good-code") return j({ access_token: "ghu_person" });
        if (body.code === "good-code-202") return j({ access_token: "ghu_person_202" });
      }
      return j({ error: "bad_verification_code" });
    }
    if (url.origin !== API) throw new Error(`unexpected network call to ${input}`);
    let m: RegExpExecArray | null;
    if (url.pathname === "/app") return appAuth(h) ? j({ slug: "cmux-cloud-test" }) : j({}, 401);
    if ((m = /^\/app\/installations\/(\d+)$/.exec(url.pathname))) {
      if (!appAuth(h)) return j({}, 401);
      const i = installations.get(Number(m[1]));
      return i ? j({ id: Number(m[1]), account: { login: i.account, type: i.type }, repository_selection: i.selection ?? "selected", suspended_at: null }) : j({}, 404);
    }
    if ((m = /^\/app\/installations\/(\d+)\/access_tokens$/.exec(url.pathname)) && method === "POST") {
      if (!appAuth(h)) return j({}, 401);
      const id = Number(m[1]);
      const i = installations.get(id);
      if (!i) return j({ message: "Not Found" }, 404);
      const repos = (body.repositories as string[] | undefined) ?? null;
      const permissions = body.permissions as Record<string, string> | undefined;
      if (repos?.some((r) => !i.repos.includes(r))) return j({ message: "There is at least one repository that does not exist or is not accessible" }, 422);
      const token = `ghs_${id}_${repos?.join("+") ?? "all"}_${++n}`;
      minted.set(token, { installation: id, repos, permissions });
      mintedRequests.push({ installation: id, repos, permissions });
      const life = repos?.[0] === "short" ? 5 * MIN : 60 * MIN;
      return j({ token, expires_at: new Date(clock() + life).toISOString() }, 201);
    }
    if (url.pathname === "/installation/repositories") {
      const t = minted.get(bearer);
      if (!t) return j({}, 401);
      const i = installations.get(t.installation)!;
      const page = Number(url.searchParams.get("page") ?? 1);
      const slice = i.repos.slice((page - 1) * 100, page * 100);
      return j({
        total_count: i.repos.length,
        repositories: slice.map((name) => ({ name, full_name: `${i.account}/${name}`, private: true, default_branch: "main", owner: { login: i.account }, permissions: { push: true } })),
      });
    }
    if (url.pathname === "/user") {
      const p = people.get(bearer);
      return p ? j({ login: p.login }) : j({ message: "Bad credentials" }, 401);
    }
    if (url.pathname === "/user/installations") {
      if (bearer === "ghu_person") return j({ installations: [{ id: 101 }] });
      if (bearer === "ghu_person_202") return j({ installations: [{ id: 202 }] });
      return j({}, 401);
    }
    if ((m = /^\/repos\/([^/]+\/[^/]+)$/.exec(url.pathname))) {
      const p = people.get(bearer);
      if (!p) return j({}, 401);
      const access = p.repos[m[1]!];
      return access ? j({ full_name: m[1], permissions: { pull: true, push: access === "push" } }) : j({}, 404);
    }
    return j({ message: `fake GitHub has no ${method} ${url.pathname}` }, 404);
  }
  return { fetch: fetchFake, installations, people, device, calls, mintedRequests, count: (c: string) => calls.filter((x) => x === c).length };
}

export const ENV = {
  CLOUD_TS_GITHUB_APP_ID: "4242",
  CLOUD_TS_GITHUB_APP_PRIVATE_KEY: PKCS1_PEM.replace(/\n/g, "\\n"), // as it sits in an env file
  CLOUD_TS_GITHUB_APP_CLIENT_ID: "Iv1.client",
  CLOUD_TS_GITHUB_APP_CLIENT_SECRET: "shh",
  CLOUD_TS_GITHUB_API_URL: API,
  CLOUD_TS_GITHUB_WEB_URL: WEB,
};

/**
 * A private git host over smart HTTP (`git http-backend`), for clones and pushes through the
 * machine's credential helper. Repositories live at `<root>/<owner>/<name>.git`; every request
 * needs Basic auth that `allow(repo, password)` accepts, else 401 (git then asks its helpers).
 * `seen` records each authenticated request's repo, service and password.
 */
export function fakeGitHost(root: string, allow: (repo: string, password: string) => boolean) {
  const seen: { repo: string; service: string; password: string }[] = [];
  const server = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    async fetch(req) {
      const url = new URL(req.url);
      const m = /^\/([^/]+\/[^/]+?)(?:\.git)?\/(info\/refs|git-upload-pack|git-receive-pack)$/.exec(url.pathname);
      if (!m) return new Response("not found", { status: 404 });
      const repo = m[1]!;
      const [, password = ""] = Buffer.from((req.headers.get("authorization") ?? "").replace(/^Basic /, ""), "base64").toString().split(/:(.*)/s);
      if (!password || !allow(repo, password)) return new Response("auth", { status: 401, headers: { "www-authenticate": 'Basic realm="fake"' } });
      const service = url.searchParams.get("service") ?? m[2]!;
      seen.push({ repo, service, password });
      const p = Bun.spawn(["git", "http-backend"], {
        env: {
          PATH: process.env.PATH ?? "/usr/bin:/bin",
          GIT_PROJECT_ROOT: root,
          GIT_HTTP_EXPORT_ALL: "1",
          PATH_INFO: `/${repo}.git/${m[2]}`,
          REQUEST_METHOD: req.method,
          QUERY_STRING: url.search.slice(1),
          CONTENT_TYPE: req.headers.get("content-type") ?? "",
          HTTP_CONTENT_ENCODING: req.headers.get("content-encoding") ?? "",
          REMOTE_USER: "fake",
          REMOTE_ADDR: "127.0.0.1",
          GIT_CONFIG_GLOBAL: "/dev/null",
        },
        stdin: new Uint8Array(await req.arrayBuffer()),
        stdout: "pipe",
        stderr: "ignore",
      });
      const out = Buffer.from(await new Response(p.stdout).arrayBuffer());
      await p.exited;
      const split = out.indexOf("\r\n\r\n");
      const head = out.subarray(0, split).toString();
      const headers = new Headers();
      let status = 200;
      for (const line of head.split("\r\n")) {
        const [k, v = ""] = line.split(/:\s*(.*)/s);
        if (k!.toLowerCase() === "status") status = Number(v.split(" ")[0]);
        else if (k) headers.set(k, v);
      }
      return new Response(out.subarray(split + 4), { status, headers });
    },
  });
  return { url: `http://127.0.0.1:${server.port}`, seen, stop: () => server.stop(true) };
}
