/**
 * What a run of the service smoke says it tested. A create the team's quota refuses tests nothing after it, and for
 * weeks that looked like any other step that may fail: the job was green and nobody saw that exec, pause and delete
 * never ran in production (2026-12-26, "limit of 20 VMs" on every run read back to 2026-12-12).
 */
import { appendFileSync } from "node:fs";
import type { Answer } from "./create-retry.ts";

export type SmokeState = "passed" | "failed" | "not-run";

/** The smoke could not start its machine for a reason that says nothing about the Worker. */
export class NotRun extends Error {}

/** The team already has as many machines as it may have (src/handlers/vms.ts). A rate limit is another budget. */
export const refusedByVmQuota = (answer: Answer): boolean =>
  answer.status === 429 && typeof answer.body === "object" && answer.body !== null && Reflect.get(answer.body, "budget") === "vms";

export const stateOf = (error: unknown): SmokeState => (error instanceof NotRun ? "not-run" : "failed");

/** One line, for a job output: a reason can quote an answer's body. */
export const oneLine = (text: string): string => text.replace(/\s+/g, " ").trim().slice(0, 300);

/** Writes `service` and `reason` to the step's outputs; without GITHUB_OUTPUT (a local run) nothing. */
export const recordOutcome = (state: SmokeState, reason: string, file = process.env["GITHUB_OUTPUT"] ?? ""): void => {
  if (file !== "") appendFileSync(file, `service=${state}\nreason=${oneLine(reason)}\n`);
};
