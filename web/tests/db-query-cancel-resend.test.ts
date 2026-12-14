import { describe, expect, test } from "bun:test";
import { POSTGRES_JS_CANCEL_RESEND_MS, POSTGRES_JS_CANCEL_RESENDS, watchPostgresJsQuery } from "../db/client";

// A stand-in for a postgres.js query: lazy until `then`, "sent" when
// postgres.js assigns its statement, and cancellable through `canceller`,
// which postgres.js's own `cancel()` clears after one call.
function fakeQuery() {
  let settle: (value: unknown) => void = () => {};
  const settled = new Promise<unknown>((resolve) => { settle = resolve; });
  const cancels: number[] = [];
  const query = {
    statement: undefined as unknown,
    canceller: ((_query: unknown) => { cancels.push(performance.now()); return Promise.resolve(); }) as ((query: unknown) => unknown) | null,
    cancel() {
      return this.canceller && (this.canceller(this), this.canceller = null);
    },
    then: settled.then.bind(settled) as Promise<unknown>["then"],
  };
  return { query, cancels, settle };
}

const wait = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));

describe("postgres.js query cancellation", () => {
  test("a cancel the backend dropped is sent again until the query settles", async () => {
    const { query, cancels, settle } = fakeQuery();
    const controller = new AbortController();
    watchPostgresJsQuery(query, controller.signal);
    controller.abort();
    // Held until postgres.js sends the query.
    await wait(POSTGRES_JS_CANCEL_RESEND_MS);
    expect(cancels.length).toBe(0);
    query.statement = { string: "select pg_sleep(5)" };
    // PostgreSQL ignored the first cancel (it arrived before the statement
    // started): the query is still running, so the cancel goes out again.
    await wait(POSTGRES_JS_CANCEL_RESEND_MS * 3.5);
    expect(cancels.length).toBeGreaterThanOrEqual(3);
    settle([]);
    await wait(0);
    const afterSettle = cancels.length;
    await wait(POSTGRES_JS_CANCEL_RESEND_MS * 2);
    expect(cancels.length).toBe(afterSettle);
  });

  test("resends stop after the bound", async () => {
    const { query, cancels, settle } = fakeQuery();
    const controller = new AbortController();
    watchPostgresJsQuery(query, controller.signal);
    // Sent, then aborted: the cancel goes out at once.
    query.statement = { string: "select pg_sleep(60)" };
    controller.abort();
    await wait(POSTGRES_JS_CANCEL_RESEND_MS * (POSTGRES_JS_CANCEL_RESENDS + 5));
    expect(cancels.length).toBe(POSTGRES_JS_CANCEL_RESENDS + 1);
    settle([]);
  }, 10_000);

  test("a query that settles before the abort is never cancelled", async () => {
    const { query, cancels, settle } = fakeQuery();
    const controller = new AbortController();
    watchPostgresJsQuery(query, controller.signal);
    query.statement = { string: "select 1" };
    settle([]);
    await wait(0);
    controller.abort();
    await wait(POSTGRES_JS_CANCEL_RESEND_MS * 2);
    expect(cancels.length).toBe(0);
  });
});
