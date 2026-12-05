// The feedback tracker is called directly with fetch, never through a vendor
// client package. This holds our request to the contract recorded in
// tests/fixtures/feedback-tracker-contract.json, and checks every recorded
// answer maps to the outcome /api/feedback acts on. No real key: a placeholder.

import { afterAll, afterEach, describe, expect, test } from "bun:test";

import contract from "./fixtures/feedback-tracker-contract.json";
import {
  type CliFeedback,
  forwardCliFeedback,
  type FeedbackTracker,
} from "../app/api/feedback/feedbackTracker";

const KEY = "placeholder-key-not-real";
const tracker: FeedbackTracker = {
  url: `https://feedback-tracker.test/evals${contract.request.path}`,
  apiKey: KEY,
  domain: "cmux.com",
};
const report: CliFeedback = {
  title: "The sidebar loses its width",
  body: "It resets after a restart.",
  type: "bug",
  email: "person@example.com",
  meta: { cliVersion: "0.1.0", os: "macos", arch: "aarch64", agent: "claude-code" },
};

const realFetch = globalThis.fetch;
// Every console.error line, to prove the key is never logged.
const realError = console.error;
const logged: unknown[][] = [];
console.error = (...line: unknown[]) => {
  logged.push(line);
};
type Call = { url: string; init: RequestInit };
let calls: Call[] = [];

function answer(status: number, body: unknown): void {
  calls = [];
  globalThis.fetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
    calls.push({ url: String(input), init: init ?? {} });
    const text = typeof body === "string" ? body : JSON.stringify(body);
    return new Response(text, { status, headers: { "content-type": "application/json" } });
  }) as typeof fetch;
}

afterEach(() => {
  globalThis.fetch = realFetch;
  logged.length = 0;
});
afterAll(() => {
  console.error = realError;
});

describe("feedback tracker contract", () => {
  test("the request has exactly the recorded method, path, headers and body shape", async () => {
    answer(201, contract.responses[0].body);
    await forwardCliFeedback(report, tracker);
    expect(calls).toHaveLength(1);
    const { url, init } = calls[0];
    expect(new URL(url).pathname.endsWith(contract.request.path)).toBe(true);
    expect(init.method).toBe(contract.request.method);
    expect(init.redirect).toBe("error");
    expect(init.signal).toBeDefined();

    const headers = new Headers(init.headers);
    expect([...headers.keys()].sort()).toEqual(Object.keys(contract.request.headers).sort());
    expect(headers.get("content-type")).toBe(contract.request.headers["content-type"]);
    expect(headers.get("authorization")).toBe(`Bearer ${KEY}`);

    const body = JSON.parse(String(init.body)) as Record<string, unknown>;
    expect(Object.keys(body).sort()).toEqual(contract.request.bodyKeys);
    expect(body.domain).toBe("cmux.com");
    expect(body.maskSecrets).toBe(false);
    expect(contract.request.types).toContain(body.type as string);
    const meta = body.meta as Record<string, unknown>;
    for (const key of Object.keys(meta)) expect(contract.request.metaKeys).toContain(key);
    // The reporter's email stays in cmux's own storage and inbox.
    expect(String(init.body)).not.toContain("person@example.com");
  });

  for (const recorded of contract.responses) {
    test(`a recorded ${recorded.status} answer maps to ${recorded.expect.kind}`, async () => {
      answer(recorded.status, recorded.body);
      const result = await forwardCliFeedback(report, tracker);
      expect(result).toMatchObject(recorded.expect);
      // Whatever the answer, the key is never logged.
      for (const line of logged) expect(JSON.stringify(line)).not.toContain(KEY);
    });
  }
});
