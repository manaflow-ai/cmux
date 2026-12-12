import { expect, test } from "bun:test";
import { startModelProxy } from "../apps/machine/src/model-proxy.ts";

test("the loopback relay: harness env is fixed, the route's URL and token are swapped per request, a new token reaches the next request", async () => {
  const seen: { path: string; auth: string | null; body: string }[] = [];
  const upstream = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    async fetch(req) {
      const u = new URL(req.url);
      seen.push({ path: u.pathname + u.search, auth: req.headers.get("authorization"), body: await req.text() });
      return new Response("data: one\n\ndata: two\n\n", { headers: { "content-type": "text/event-stream" } });
    },
  });
  const env: Record<string, string | undefined> = { CLOUD_TS_MODEL_PROXY: "1" };
  expect(startModelProxy({})).toBeNull();
  const proxy = startModelProxy(env)!;
  try {
    // What a harness inherits: a loopback URL and a placeholder, before any route is known.
    expect(env.ANTHROPIC_BASE_URL).toMatch(/^http:\/\/127\.0\.0\.1:\d+\/anthropic$/);
    expect(env.OPENAI_BASE_URL).toMatch(/\/openai$/);
    const harnessEnv = { ...env };
    const call = (base: string, path: string) =>
      fetch(base + path, { method: "POST", headers: { authorization: `Bearer ${harnessEnv.ANTHROPIC_AUTH_TOKEN}`, "x-keep": "1" }, body: "{}" });
    expect((await call(env.ANTHROPIC_BASE_URL!, "/v1/messages")).status).toBe(503);

    expect(proxy.take("PATH", "/bin")).toBe(false);
    expect(proxy.take("ANTHROPIC_BASE_URL", `http://127.0.0.1:${upstream.port}/v1/model/anthropic`)).toBe(true);
    expect(proxy.take("ANTHROPIC_AUTH_TOKEN", "cmr_one")).toBe(true);
    expect(proxy.take("OPENAI_BASE_URL", `http://127.0.0.1:${upstream.port}/v1/model/openai/v1`)).toBe(true);
    expect(proxy.take("OPENAI_API_KEY", "cmr_one")).toBe(true);
    expect(env).toEqual(harnessEnv); // nothing a harness inherits changed

    const r = await call(env.ANTHROPIC_BASE_URL!, "/v1/messages?beta=true");
    expect([r.status, await r.text()]).toEqual([200, "data: one\n\ndata: two\n\n"]);
    expect(seen.at(-1)).toEqual({ path: "/v1/model/anthropic/v1/messages?beta=true", auth: "Bearer cmr_one", body: "{}" });
    await call(env.OPENAI_BASE_URL!, "/responses");
    expect(seen.at(-1)!.path).toBe("/v1/model/openai/v1/responses");

    proxy.take("ANTHROPIC_AUTH_TOKEN", "cmr_two");
    await call(env.ANTHROPIC_BASE_URL!, "/v1/messages");
    expect(seen.at(-1)!.auth).toBe("Bearer cmr_two");
  } finally {
    proxy.stop();
    upstream.stop(true);
  }
});
