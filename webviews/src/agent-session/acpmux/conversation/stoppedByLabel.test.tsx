// A turn acpmux stopped, not the person, never reads "You stopped" (acpmux hub/stop_origin.rs).
// Leo, 2026-12-01: "what stop? i never told you to stop. wtf?" and "this is false stop attribution".
import { expect, test } from "bun:test";
import { renderToStaticMarkup } from "react-dom/server";
import type { AcpmuxRow } from "../model";
import { translate, type Translate } from "../i18n";
import { stoppedByOf } from "../stoppedBy";
import { turnTimeKey, workedLabel } from "./turns";
import { WorkedFor } from "./TurnRows";

const t: Translate = (key, values) => translate(key, values, "en");

const row = (fields: Partial<AcpmuxRow> = {}): AcpmuxRow => ({
  id: "summary",
  version: 1,
  at: 1_000,
  kind: "turnSummary",
  status: "cancelled",
  durationMs: 279_000,
  ...fields,
});

test("the person's Stop reads as theirs; acpmux's stop names acpmux", () => {
  expect(workedLabel(t, row())).toBe("You stopped after 4m 39s");
  const byAgent = row(stoppedByOf({ kind: "agent_message", label: "another agent's message sent to interrupt" }));
  expect(turnTimeKey(byAgent)).toBe("turn.stoppedByAcpmux");
  expect(workedLabel(t, byAgent)).toBe("Stopped by acpmux after 4m 39s");
  const markup = renderToStaticMarkup(<WorkedFor row={byAgent} expanded={false} onToggle={() => {}} />);
  expect(markup).not.toContain("You stopped");
});

test("a turn_result's stoppedBy: the person's, none or junk read as the person's Stop", () => {
  expect(stoppedByOf({ kind: "person", label: "the person's Stop" })).toEqual({});
  expect(stoppedByOf(undefined)).toEqual({});
  expect(stoppedByOf("stalled")).toEqual({});
  expect(stoppedByOf({ kind: 3 })).toEqual({});
  expect(stoppedByOf({ kind: "stalled", label: "the stall watchdog" })).toEqual({
    stoppedBy: { kind: "stalled", label: "the stall watchdog" },
  });
  expect(stoppedByOf({ kind: "policy" })).toEqual({ stoppedBy: { kind: "policy" } });
});

test("a failed turn acpmux ended still reads as failed", () => {
  const stalled = row({ status: "failed", error: "stalled", ...stoppedByOf({ kind: "stalled" }) });
  expect(turnTimeKey(stalled)).toBe("turn.failedAfter");
});
