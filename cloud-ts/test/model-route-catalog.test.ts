import { afterEach, expect, test } from "bun:test";
import type { InferenceMode } from "@cloud-ts/protocol";
import { MODEL_ROUTE_INFERENCE_HEADER, MODEL_ROUTE_THREAD_HEADER } from "@cloud-ts/protocol/ext/model-route";
import { modelRoute } from "../server/control/src/features/model-route.ts";
import { setIncludedFetch, setIncludedVouch } from "../server/control/src/features/model-route/upstream.ts";
import type { FeatureCtx } from "../server/control/src/features/types.ts";
import { BunSql } from "../server/control/src/sql.ts";

const model = "particle-ai/particle-1";
const free = { state: "included", plan: "free", models: [{ id: model, name: "Particle-1", via: "Particle" }] };
const shared = { available: true, free: true, active: false, models: free.models };

afterEach(() => {
  setIncludedFetch(undefined);
  setIncludedVouch(undefined);
});

// Exercise the machine route with the same in-process upstream and owner vouch used on a hosted control plane.
async function fixture(catalog: () => Response | Promise<Response>, inferenceMode?: InferenceMode, retention = () => Response.json(shared)) {
  const sql = new BunSql(":memory:");
  const feature = modelRoute();
  const thread = { id: "chat", machineId: "machine", createdBy: "owner", model, inferenceMode };
  const ctx = {
    sql,
    env: { CLOUD_TS_INCLUDED_UPSTREAM: "https://router.test/v1/inference" },
    control: {
      getMachine: () => ({ id: thread.machineId, state: "ready" }),
      machineOwner: (machineId: string) => machineId === thread.machineId ? { machineId, teamId: null, ownerId: thread.createdBy } : undefined,
      getThread: () => thread,
      updateThread: (_: string, patch: Partial<typeof thread>) => Object.assign(thread, patch),
    },
    routeTag: () => "",
    timers: { every: () => () => {} },
  } as unknown as FeatureCtx;
  await feature.init!(ctx);
  const token = feature.mint(thread.machineId);
  const url = new URL("https://control.test/v1/model/anthropic/v1/messages");
  const routes = feature.routes!(ctx);
  const seen: { model: string; mode: string | null }[] = [];
  const paths: string[] = [];
  let legacyRouter = false;
  let reads = 0;
  setIncludedVouch(async () => "owner");
  setIncludedFetch((async (input: RequestInfo | URL, init?: RequestInit) => {
    const req = new Request(input, init);
    if (new URL(req.url).pathname.endsWith("/included")) {
      reads++;
      return catalog();
    }
    if (new URL(req.url).pathname.endsWith("/retention")) return retention();
    const { pathname, search } = new URL(req.url);
    paths.push(pathname + search);
    // A router from before mode pinning still accepts the ordinary path, ignoring the header.
    if (legacyRouter && pathname.startsWith("/v1/inference/pinned/")) return new Response(null, { status: 404 });
    const body = (await req.json()) as { model: string };
    seen.push({ model: body.model, mode: req.headers.get(MODEL_ROUTE_INFERENCE_HEADER) });
    return new Response(null);
  }) as typeof fetch);
  const call = async (asked = model, suffix = "") => {
    const target = new URL(url + suffix);
    const route = routes[`POST ${target.pathname}`]!;
    if (typeof route === "function") throw new Error("Expected a machine route");
    const req = new Request(target, {
      method: "POST",
      headers: { authorization: `Bearer ${token}`, [MODEL_ROUTE_THREAD_HEADER]: thread.id, [MODEL_ROUTE_INFERENCE_HEADER]: "zdr" },
      body: JSON.stringify({ model: asked, max_tokens: 16, messages: [{ role: "user", content: "hi" }] }),
    });
    return (await route.handler(Object.assign(req, { params: {} }), { url: target, principal: null })).status;
  };
  const status = async () => {
    const get = routes["GET /v1/model-route/inference"]!;
    if (typeof get !== "function") throw new Error("Expected an account route");
    const principal = { kind: "user" as const, role: "member" as const, userId: thread.createdBy, teamId: "team" };
    const req = Object.assign(new Request(new URL("/v1/model-route/inference", url)), { params: {} });
    return (await get(req, { url: new URL(req.url), principal })).json();
  };
  return {
    call, status, seen, paths, reads: () => reads, thread,
    rollback() { legacyRouter = true; },
    close() {
      feature.shutdown?.(ctx);
      sql.db.close();
    },
  };
}

for (const mode of ["free", "free_zdr", "zdr", "plan_zdr"] as const) {
  test(`Cloud ${mode} pins Messages and counts and never retries via the account default`, async () => {
    const route = await fixture(
      () => Response.json({ ...free, plan: "next_pro", default_model: model }),
      mode === "plan_zdr" ? undefined : mode,
    );
    try {
      const suffixes = ["?beta=true", "/count_tokens?beta=true"];
      const paths = suffixes.map((suffix) => "/v1/inference/pinned/v1/messages" + suffix);
      for (const suffix of suffixes) expect(await route.call(model, suffix)).toBe(200);
      expect(route.paths).toEqual(paths);
      expect(route.seen).toEqual([{ model, mode }, { model, mode }]);
      route.rollback();
      for (const suffix of suffixes) expect(await route.call(model, suffix)).toBe(404);
      expect(route.paths).toEqual([...paths, ...paths]);
      expect(route.seen).toHaveLength(2);
    } finally {
      route.close();
    }
  });
}

test("an unscoped chat retries a missing catalog but never adopts a shared default", async () => {
  const failures = [
    new Response("unavailable", { status: 503 }),
    new Response("invalid json"),
    Response.json({ state: "unavailable" }),
    Response.json({ ...free, plan: null }),
    Response.json({ ...free, plan: "unknown" }),
    Response.json({ ...free, plan: "next_pro", models: [null] }),
    Response.json({ ...free, models: [] }),
  ];
  const route = await fixture(() => failures.shift() ?? Response.json(free));
  try {
    const count = failures.length;
    for (let i = 0; i < count; i++) expect(await route.call()).toBe(503);
    expect(route.seen).toEqual([]);
    expect(route.thread.inferenceMode).toBeUndefined();
    expect(await route.call()).toBe(400);
    expect(route.seen).toEqual([]);
    expect(route.thread.inferenceMode).toBeUndefined();
    expect(route.reads()).toBe(count + 1);
  } finally {
    route.close();
  }
});

test("concurrent calls on a legacy chat share the unresolved catalog and pin its trial mode", async () => {
  const waiting = Promise.withResolvers<void>();
  const answer = Promise.withResolvers<Response>();
  const route = await fixture(() => {
    waiting.resolve();
    return answer.promise;
  });
  try {
    const first = route.call();
    await waiting.promise;
    const second = route.call();
    // Both handlers use in-memory requests. Drain the pending request jobs before answering the catalog.
    await new Promise<void>((resolve) => setImmediate(resolve));
    expect(route.seen).toEqual([]);
    expect(route.reads()).toBe(1);
    answer.resolve(Response.json({
      ...free,
      default_model: model,
      models: [{ ...free.models[0], zdr: true }],
      zdr_trial: { remaining: 1, limit: 5, used: 4 },
    }));
    expect(await Promise.all([first, second])).toEqual([200, 200]);
    expect(route.seen).toEqual([{ model, mode: "free_zdr" }, { model, mode: "free_zdr" }]);
    expect(route.thread.inferenceMode).toBe("free_zdr");
  } finally {
    answer.resolve(new Response(null, { status: 503 }));
    route.close();
  }
});

test("a pending catalog read cannot spend credits after a concurrent change to prepaid", async () => {
  const waiting = Promise.withResolvers<void>();
  const answer = Promise.withResolvers<Response>();
  const route = await fixture(() => {
    waiting.resolve();
    return answer.promise;
  });
  try {
    const first = route.call();
    await waiting.promise;
    route.thread.inferenceMode = "zdr";
    answer.resolve(Response.json({ ...free, default_model: model, zdr_trial: { remaining: 1, limit: 5, used: 4 } }));
    expect(await first).toBe(503);
    expect(route.seen).toEqual([]);
  } finally {
    answer.resolve(new Response(null, { status: 503 }));
    route.close();
  }
});

test("a malformed plan cannot advertise a paid default to a new chat", async () => {
  const route = await fixture(() => Response.json({ ...free, plan: "unknown", default_model: model }));
  try {
    // A machine call establishes the owner's vouch for the subsequent account read.
    expect(await route.call()).toBe(503);
    expect(await route.status()).toEqual({ state: "unavailable", reason: "upstream" });
    expect(route.reads()).toBe(2);
    expect(route.seen).toEqual([]);
  } finally {
    route.close();
  }
});

test("an explicit choice survives a catalog outage and covers background aliases", async () => {
  const route = await fixture(() => new Response(null, { status: 503 }), "free_zdr");
  try {
    expect(await route.call("claude-opus-5-5")).toBe(200);
    expect(route.seen).toEqual([{ model, mode: "free_zdr" }]);
    expect(route.reads()).toBe(0);
  } finally {
    route.close();
  }
});

test("an unmarked paid chat stays on the plan's ZDR route after an account opts into sharing", async () => {
  const route = await fixture(
    () => Response.json({ ...free, plan: "next_pro", default_model: model }),
    undefined,
    () => Response.json({ ...shared, active: true }),
  );
  try {
    expect(await route.call("claude-sonnet")).toBe(200);
    expect(route.seen).toEqual([{ model, mode: "plan_zdr" }]);
    expect(route.thread.inferenceMode).toBeUndefined();
  } finally {
    route.close();
  }
});

test("a prepaid-only catalog clears a cached paid default and cannot pin an unscoped chat", async () => {
  let paid = true;
  const route = await fixture(
    () => Response.json({ ...free, plan: paid ? "next_pro" : "free", models: [{ ...free.models[0], zdr: true }] }),
    undefined,
    () => Response.json({ available: false, models: [] }),
  );
  try {
    expect(await route.call()).toBe(200);
    paid = false;
    // A legacy client can send another turn without refreshing the picker after a downgrade.
    expect(await route.call()).toBe(503);
    const status = await route.status();
    expect(status).toMatchObject({ state: "included", offer: [{ credits_required: true }] });
    expect(status).not.toHaveProperty("default");
    expect(await route.call()).toBe(503);
    expect(route.seen).toEqual([{ model, mode: "plan_zdr" }]);
    expect(route.thread.inferenceMode).toBeUndefined();
  } finally {
    route.close();
  }
});

test("recovering a retention read cannot opt an old chat into sharing", async () => {
  let down = true;
  const route = await fixture(() => Response.json(free), undefined, () => down ? new Response(null, { status: 503 }) : Response.json(shared));
  try {
    expect(await route.call()).toBe(503);
    expect(route.seen).toEqual([]);
    down = false;
    expect(await route.call()).toBe(400);
    expect(route.seen).toEqual([]);
    expect(route.thread.inferenceMode).toBeUndefined();
  } finally {
    route.close();
  }
});
