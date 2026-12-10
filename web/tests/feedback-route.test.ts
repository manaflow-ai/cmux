const priorVercel = process.env.VERCEL;

import { afterAll, afterEach, describe, expect, mock, test } from "bun:test";
import {
  checkRateLimit,
  installVercelFirewallMock,
} from "./vercel-firewall-mock";

const sendEmail = mock(async () => ({ data: { id: "email-1" }, error: null }));

installVercelFirewallMock();

mock.module("resend", () => ({
  Resend: class {
    readonly emails = { send: sendEmail };
  },
}));

type StoredRow = Record<string, unknown>;
let storedRows: StoredRow[] = [];
let storeAnswer: "ok" | "fail" = "ok";
const STORED_ID = "11111111-2222-4333-8444-555555555555";
mock.module("../services/cliFeedback/store", () => ({
  storeCliFeedback: async (row: StoredRow) => {
    if (storeAnswer === "fail") return null;
    storedRows.push(row);
    return STORED_ID;
  },
}));

const { POST } = await import("../app/api/feedback/route");

afterEach(() => {
  checkRateLimit.mockClear();
  checkRateLimit.mockResolvedValue({ rateLimited: false, error: null });
  sendEmail.mockClear();
  if (priorVercel === undefined) {
    delete process.env.VERCEL;
  } else {
    process.env.VERCEL = priorVercel;
  }
});

afterAll(() => {
  restoreEnv("VERCEL", priorVercel);
  globalThis.fetch = realFetch;
});

const realFetch = globalThis.fetch;
type TrackerCall = { url: string; init: RequestInit };
let trackerCalls: TrackerCall[] = [];

/** Every outbound fetch goes to the fake tracker, which answers `status` with `body` (or throws). */
function fakeTracker(status: number, body: unknown): void {
  trackerCalls = [];
  globalThis.fetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
    trackerCalls.push({ url: String(input), init: init ?? {} });
    if (status === 0) throw new TypeError("network down");
    return new Response(JSON.stringify(body), {
      status,
      headers: { "content-type": "application/json" },
    });
  }) as typeof fetch;
}

describe("feedback route", () => {
  test("fails open when the Vercel firewall rule is missing", async () => {
    // A deleted rule is an operator action (no limit wanted), not an outage.
    process.env.VERCEL = "1";
    checkRateLimit.mockResolvedValue({ rateLimited: false, error: "not-found" });

    const res = await POST(feedbackRequest());

    expect(res.status).toBe(200);
    expect(await res.json()).toEqual({ ok: true });
    expect(sendEmail).toHaveBeenCalled();
  });

  test("fails closed when the Vercel firewall check errors", async () => {
    process.env.VERCEL = "1";
    checkRateLimit.mockResolvedValue({ rateLimited: false, error: "firewall-unavailable" });

    const res = await POST(feedbackRequest());

    expect(res.status).toBe(503);
    expect(await res.json()).toEqual({ error: "service_unavailable" });
    expect(sendEmail).not.toHaveBeenCalled();
  });

  test("fails closed when the Vercel firewall check throws", async () => {
    process.env.VERCEL = "1";
    (checkRateLimit as unknown as {
      mockImplementation(next: () => Promise<never>): void;
    }).mockImplementation(async () => {
      throw new Error("firewall transport down");
    });

    const res = await POST(feedbackRequest());

    expect(res.status).toBe(503);
    expect(await res.json()).toEqual({ error: "service_unavailable" });
    expect(sendEmail).not.toHaveBeenCalled();
  });
});

describe("feedback route: CLI reports", () => {
  afterEach(() => {
    globalThis.fetch = realFetch;
    storedRows = [];
    storeAnswer = "ok";
  });

  test("stores the report and forwards only the validated fields to the tracker", async () => {
    fakeTracker(201, { id: "rep_1", similarCount: 2 });

    const res = await POST(cliRequest({ email: "me@example.test" }, {
      "x-forwarded-for": "203.0.113.9",
      cookie: "session=abc",
      authorization: "Bearer caller-token",
    }));

    expect(res.status).toBe(201);
    expect(await res.json()).toEqual({ ok: true, id: STORED_ID, similarCount: 2 });
    expect(trackerCalls).toHaveLength(1);
    const call = trackerCalls[0];
    expect(call.url).toBe("https://feedback-tracker.test/api/feedback");
    const headers = new Headers(call.init.headers);
    expect([...headers.keys()].sort()).toEqual(["authorization", "content-type"]);
    expect(headers.get("authorization")).toBe("Bearer tracker-test-key");
    expect(JSON.parse(String(call.init.body))).toEqual({
      domain: "cmux.com",
      title: "Split pane loses focus",
      body: "Ran cmux split; focus went to the old pane.",
      type: "bug",
      meta: { cliVersion: "cmux 0.9.1", os: "darwin arm64", agent: "claude-code" },
      maskSecrets: false,
    });
    expect(String(call.init.body)).not.toContain("me@example.test");
    // Our own copy: the report, the email, the tracker's answer; no IP or headers.
    expect(storedRows).toEqual([{
      type: "bug",
      title: "Split pane loses focus",
      body: "Ran cmux split; focus went to the old pane.",
      email: "me@example.test",
      cliVersion: "0.9.1",
      os: "darwin",
      arch: "arm64",
      agent: "claude-code",
      trackerStatus: "sent",
      trackerId: "rep_1",
      similarCount: 2,
    }]);
    expect(JSON.stringify(storedRows)).not.toContain("203.0.113.9");
    // The reply address goes to cmux's own inbox, with both ids.
    expect(sendEmail).toHaveBeenCalledTimes(1);
    const sent = (sendEmail.mock.calls[0] as unknown as [Record<string, unknown>])[0];
    expect(sent.replyTo).toBe("me@example.test");
    expect(String(sent.text)).toContain("Tracker id: rep_1");
    expect(String(sent.text)).toContain(`Report id: ${STORED_ID}`);
  });

  test("sends no inbox copy when the person gave no email", async () => {
    fakeTracker(201, { id: "rep_2", similarCount: 0 });

    const res = await POST(cliRequest());

    expect(res.status).toBe(201);
    expect(await res.json()).toEqual({ ok: true, id: STORED_ID, similarCount: 0 });
    expect(sendEmail).not.toHaveBeenCalled();
  });

  test("a tracker error, refusal, rate limit or timeout never fails the report", async () => {
    const cases: [number, unknown, string][] = [
      [500, { error: "internal" }, "unavailable"],
      [0, {}, "unavailable"],
      [401, { error: "invalid_api_key" }, "unavailable"],
      [403, { error: "forbidden" }, "unavailable"],
      [400, { error: "domain_not_owned", message: "nope" }, "unavailable"],
      [400, { error: "invalid_request", message: "title too long" }, "invalid_request"],
      [429, { error: "rate_limited", retryAfterSeconds: 60 }, "rate_limited"],
    ];
    for (const [status, body, trackerStatus] of cases) {
      storedRows = [];
      sendEmail.mockClear();
      fakeTracker(status, body);

      const res = await POST(cliRequest());

      expect(res.status).toBe(201);
      expect(await res.json()).toEqual({ ok: true, id: STORED_ID, similarCount: 0 });
      expect(storedRows).toHaveLength(1);
      expect(storedRows[0]).toMatchObject({ trackerStatus, trackerId: null, similarCount: null });
      // The tracker did not take it, so people see it in the inbox, with our id.
      expect(sendEmail).toHaveBeenCalledTimes(1);
      const sent = (sendEmail.mock.calls[0] as unknown as [Record<string, unknown>])[0];
      expect(String(sent.text)).toContain(`Report id: ${STORED_ID}`);
      expect("replyTo" in sent).toBe(false);
    }
  });

  test("a tracker that never answers is cut off and the report is still stored", async () => {
    trackerCalls = [];
    globalThis.fetch = ((_input: RequestInfo | URL, init?: RequestInit) =>
      new Promise((_resolve, reject) => {
        init?.signal?.addEventListener("abort", () => reject(init.signal?.reason));
      })) as typeof fetch;

    const started = Date.now();
    const res = await POST(cliRequest());

    expect(res.status).toBe(201);
    expect(Date.now() - started).toBeLessThan(9_000);
    expect(storedRows[0]).toMatchObject({ trackerStatus: "unavailable" });
  }, 15_000);

  test("a possible secret is refused before anything is stored or sent", async () => {
    fakeTracker(201, { id: "never" });

    const res = await POST(cliRequest({
      body: "my key is ghp_abcdefghijklmnopqrstuvwxyz0123456789",
    }));

    expect(res.status).toBe(400);
    expect((await res.json()).error).toBe("possible_secret");
    expect(trackerCalls).toHaveLength(0);
    expect(storedRows).toHaveLength(0);
    expect(sendEmail).not.toHaveBeenCalled();
  });

  test("the tracker's possible-secret refusal is passed back and nothing is stored", async () => {
    fakeTracker(400, { error: "possible_secret", message: "report looks like it contains a secret" });

    const res = await POST(cliRequest());

    expect(res.status).toBe(400);
    expect(await res.json()).toEqual({
      error: "possible_secret",
      message: "report looks like it contains a secret",
    });
    expect(storedRows).toHaveLength(0);
    expect(sendEmail).not.toHaveBeenCalled();
  });

  test("a database failure keeps a report the tracker took", async () => {
    storeAnswer = "fail";
    fakeTracker(201, { id: "rep_3", similarCount: 1 });

    const res = await POST(cliRequest());

    expect(res.status).toBe(201);
    expect(await res.json()).toEqual({ ok: true, id: "rep_3", similarCount: 1 });
    expect(sendEmail).not.toHaveBeenCalled();
  });

  test("with the database and the tracker both down, the inbox gets the report", async () => {
    storeAnswer = "fail";
    fakeTracker(500, {});

    const res = await POST(cliRequest({ email: "me@example.test" }));

    expect(res.status).toBe(201);
    expect(await res.json()).toEqual({ ok: true, similarCount: 0 });
    expect(sendEmail).toHaveBeenCalledTimes(1);
    const sent = (sendEmail.mock.calls[0] as unknown as [Record<string, unknown>])[0];
    expect(sent.subject).toBe("cmux CLI feedback [bug] Split pane loses focus");
    expect(sent.replyTo).toBe("me@example.test");
  });

  test("with all three down, the CLI gets 503", async () => {
    storeAnswer = "fail";
    fakeTracker(500, {});
    nextEmailSend(async () => ({ data: null, error: { name: "x" } }));

    const res = await POST(cliRequest());

    expect(res.status).toBe(503);
    expect((await res.json()).error).toBe("service_unavailable");
  });

  test("refuses an invalid report before calling the tracker", async () => {
    fakeTracker(201, { id: "never" });

    const res = await POST(cliRequest({ title: "short" }));

    expect(res.status).toBe(400);
    expect((await res.json()).error).toBe("invalid_request");
    expect(trackerCalls).toHaveLength(0);
    expect(storedRows).toHaveLength(0);
    expect(sendEmail).not.toHaveBeenCalled();
  });

  test("the CLI path is rate limited like the app path, in the CLI's error shape", async () => {
    process.env.VERCEL = "1";
    checkRateLimit.mockResolvedValue({ rateLimited: true, error: null });
    fakeTracker(201, { id: "never" });

    const res = await POST(cliRequest());

    expect(res.status).toBe(429);
    expect((await res.json()).error).toBe("rate_limited");
    expect(trackerCalls).toHaveLength(0);
    expect(storedRows).toHaveLength(0);
  });

  test("a failed inbox copy does not fail a stored report", async () => {
    fakeTracker(201, { id: "rep_4", similarCount: 1 });
    nextEmailSend(async () => {
      throw new Error("mail down");
    });

    const res = await POST(cliRequest({ email: "me@example.test" }));

    expect(res.status).toBe(201);
    expect(await res.json()).toEqual({ ok: true, id: STORED_ID, similarCount: 1 });
  });
});

/** The next email send answers with `next` instead of the default success. */
function nextEmailSend(next: () => Promise<unknown>): void {
  (sendEmail as unknown as {
    mockImplementationOnce(impl: () => Promise<unknown>): void;
  }).mockImplementationOnce(next);
}

function cliRequest(
  overrides: Record<string, unknown> = {},
  headers: Record<string, string> = {},
): Request {
  return new Request("https://cmux.test/api/feedback", {
    method: "POST",
    headers: { "content-type": "application/json; charset=utf-8", ...headers },
    body: JSON.stringify({
      title: "Split pane loses focus",
      body: "Ran cmux split; focus went to the old pane.",
      type: "bug",
      meta: { cliVersion: "0.9.1", os: "darwin", arch: "arm64", agent: "claude-code" },
      ...overrides,
    }),
  });
}

function feedbackRequest(): Request {
  const form = new FormData();
  form.set("email", "user@example.test");
  form.set("message", "The app crashed while opening a workspace.");
  return new Request("https://cmux.test/api/feedback", {
    method: "POST",
    body: form,
  });
}

function restoreEnv(key: string, value: string | undefined): void {
  if (value === undefined) {
    delete process.env[key];
    return;
  }
  process.env[key] = value;
}
