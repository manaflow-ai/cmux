import { afterAll, describe, expect, test } from "bun:test";
import { randomUUID } from "node:crypto";
import { sql } from "drizzle-orm";

import { closeCloudDbForTests, cloudDb } from "../db/client";
import { storeCliFeedback } from "../services/cliFeedback/store";

const enabled = process.env.CMUX_DB_TEST === "1";
const dbTest = enabled ? test : test.skip;
const titles: string[] = [];

afterAll(async () => {
  if (!enabled) return;
  for (const title of titles) {
    await cloudDb().execute(sql`delete from cli_feedback_reports where title = ${title}`);
  }
  await closeCloudDbForTests();
});

describe("cli_feedback_reports", () => {
  dbTest("stores a report with the tracker's answer and returns its id", async () => {
    const title = `Split pane loses focus ${randomUUID()}`;
    titles.push(title);

    const id = await storeCliFeedback({
      type: "bug",
      title,
      body: "Ran cmux split.",
      email: null,
      cliVersion: "0.9.1",
      os: "darwin",
      arch: "arm64",
      agent: "claude-code",
      trackerStatus: "unavailable",
      trackerId: null,
      similarCount: null,
    });

    expect(id).toMatch(/^[0-9a-f-]{36}$/);
    const rows = await cloudDb().execute<Record<string, unknown>>(
      sql`select type, body, email, tracker_status, tracker_id, created_at from cli_feedback_reports where id = ${id}`,
    );
    const row = [...rows][0];
    expect(row).toMatchObject({
      type: "bug",
      body: "Ran cmux split.",
      email: null,
      tracker_status: "unavailable",
      tracker_id: null,
    });
    expect(row.created_at).toBeTruthy();
  });
});
