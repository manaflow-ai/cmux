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
  const minted = new Map<string, { installation: number; repos: string[] | null }>();
  const calls: string[] = [];
  let n = 0;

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
    if (url.origin === WEB && url.pathname === "/login/oauth/access_token") {
      return body.client_id === "Iv1.client" && body.client_secret === "shh" && body.code === "good-code" ? j({ access_token: "ghu_person" }) : j({ error: "bad_verification_code" });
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
      if (repos?.some((r) => !i.repos.includes(r))) return j({ message: "There is at least one repository that does not exist or is not accessible" }, 422);
      const token = `ghs_${id}_${repos?.join("+") ?? "all"}_${++n}`;
      minted.set(token, { installation: id, repos });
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
    if (url.pathname === "/user/installations") return bearer === "ghu_person" ? j({ installations: [{ id: 101 }] }) : j({}, 401);
    if ((m = /^\/repos\/([^/]+\/[^/]+)$/.exec(url.pathname))) {
      const p = people.get(bearer);
      if (!p) return j({}, 401);
      const access = p.repos[m[1]!];
      return access ? j({ full_name: m[1], permissions: { pull: true, push: access === "push" } }) : j({}, 404);
    }
    return j({ message: `fake GitHub has no ${method} ${url.pathname}` }, 404);
  }
  return { fetch: fetchFake, installations, calls, count: (c: string) => calls.filter((x) => x === c).length };
}

export const ENV = {
  CLOUD_TS_GITHUB_APP_ID: "4242",
  CLOUD_TS_GITHUB_APP_PRIVATE_KEY: PKCS1_PEM.replace(/\n/g, "\\n"), // as it sits in an env file
  CLOUD_TS_GITHUB_API_URL: API,
  CLOUD_TS_GITHUB_WEB_URL: WEB,
};
