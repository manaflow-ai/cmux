// The feedback tracker is called directly with fetch, never through a vendor
// client package. This holds our request to the contract recorded in
// tests/fixtures/feedback-tracker-contract.json, and checks every recorded
// answer maps to exactly the outcome /api/feedback acts on. No real key: a
// placeholder, and no console line may contain it.

import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import { inspect } from "node:util";

import contract from "./fixtures/feedback-tracker-contract.json";
import {
  type CliFeedback,
  forwardCliFeedback,
  type FeedbackTracker,
} from "../app/api/feedback/feedbackTracker";

const KEY = "placeholder-key-not-real";
const tracker: FeedbackTracker = {
  url: "https://feedback-tracker.test/evals/api/feedback",
  apiKey: KEY,
  domain: "cmux.com",
};
const report: CliFeedback = {
  title: "The sidebar loses its width",
  body: "  It resets after a restart.\n",
  type: "bug",
  email: "person@example.com",
  meta: { cliVersion: "0.1.0", os: "macos", arch: "aarch64", agent: "claude-code" },
};

type Level = "error" | "warn" | "log" | "info" | "debug";
const levels: Level[] = ["error", "warn", "log", "info", "debug"];
const realFetch = globalThis.fetch;
const realConsole = Object.fromEntries(levels.map((level) => [level, console[level]]));
// Every console line, rendered the way a log sink would see it.
let logged: string[] = [];
type Call = { url: string; init: RequestInit };
let calls: Call[] = [];

beforeEach(() => {
  logged = [];
  calls = [];
  for (const level of levels) {
    console[level] = (...line: unknown[]) => {
      logged.push(line.map((part) => inspect(part, { depth: 10 })).join(" "));
    };
  }
});
afterEach(() => {
  globalThis.fetch = realFetch;
  for (const level of levels) console[level] = realConsole[level];
});

function answer(status: number, body: unknown): void {
  globalThis.fetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
    calls.push({ url: String(input), init: init ?? {} });
    const text = typeof body === "string" ? body : JSON.stringify(body);
    return new Response(text, { status, headers: { "content-type": "application/json" } });
  }) as typeof fetch;
}

function expectKeyNeverLogged(): void {
  for (const line of logged) expect(line).not.toContain(KEY);
}

describe("feedback tracker contract", () => {
  test("the request has exactly the recorded method, headers and body", async () => {
    answer(201, contract.responses[0].body);
    await forwardCliFeedback(report, tracker);
    expect(calls).toHaveLength(1);
    const { url, init } = calls[0];
    expect(url).toBe(tracker.url);
    expect(init.method).toBe(contract.request.method);
    expect(init.redirect).toBe("error");
    expect(init.cache).toBe("no-store");
    expect(init.signal).toBeInstanceOf(AbortSignal);

    const headers = new Headers(init.headers);
    expect([...headers.keys()].sort()).toEqual(Object.keys(contract.request.headers).sort());
    expect(headers.get("content-type")).toBe(contract.request.headers["content-type"]);
    expect(headers.get("authorization")).toBe(`Bearer ${KEY}`);

    const body = JSON.parse(String(init.body)) as Record<string, unknown>;
    expect(Object.keys(body).sort()).toEqual(contract.request.bodyKeys);
    expect(contract.request.types).toContain(body.type as string);
    expect(body).toEqual({
      domain: "cmux.com",
      title: "The sidebar loses its width",
      body: "It resets after a restart.",
      type: "bug",
      meta: { cliVersion: "cmux 0.1.0", os: "macos aarch64", agent: "claude-code" },
      maskSecrets: false,
    });
    // The reporter's email stays in cmux's own storage and inbox.
    expect(String(init.body)).not.toContain("person@example.com");
    expectKeyNeverLogged();
  });

  test("without an agent the meta has no agent key", async () => {
    answer(201, contract.responses[0].body);
    const meta = { ...report.meta, agent: undefined };
    await forwardCliFeedback({ ...report, meta }, tracker);
    const body = JSON.parse(String(calls[0].init.body)) as { meta: Record<string, string> };
    expect(body.meta).toEqual({ cliVersion: "cmux 0.1.0", os: "macos aarch64" });
  });

  for (const recorded of contract.responses) {
    const label = `${recorded.status} ${JSON.stringify(recorded.body).slice(0, 40)}`;
    test(`a recorded ${label} answer maps to ${recorded.expect.kind}`, async () => {
      answer(recorded.status, recorded.body);
      const result = await forwardCliFeedback(report, tracker);
      expect(result).toEqual(recorded.expect as typeof result);
      // An outage leaves one line with the status for the operator; nothing else logs.
      if (recorded.logs) {
        expect(logged).toHaveLength(1);
        expect(logged[0]).toContain("feedback.route.tracker_failed");
        expect(logged[0]).toContain(String(recorded.status));
      } else {
        expect(logged).toEqual([]);
      }
      expectKeyNeverLogged();
    });
  }

  test("a fetch that throws (timeout, DNS, refused redirect) is unavailable", async () => {
    globalThis.fetch = (async () => {
      throw new DOMException("The operation timed out.", "TimeoutError");
    }) as unknown as typeof fetch;
    expect(await forwardCliFeedback(report, tracker)).toEqual({ kind: "unavailable" });
    expectKeyNeverLogged();
  });
});
