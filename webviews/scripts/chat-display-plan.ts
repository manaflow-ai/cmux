// The Mac chat's display plans for the parity fixtures (src/agent-session/acpmux/sim/displayPlan.ts).
//
//   bun scripts/chat-display-plan.ts test/fixtures/chat-display-plan/NAME.ndjson [--family claude] [--open]
//       prints the plan the pane draws for a recorded chat, one row a line
//   bun scripts/chat-display-plan.ts --update [NAME ...] [--family claude]
//       writes test/fixtures/chat-display-plan/NAME.plan.json for each fixture (all without names);
//       a fixture's family is read from its plan, so `--family` is needed only for a new fixture
//   bun scripts/chat-display-plan.ts --check
//       exits 1 when a committed plan is not what the pane draws now (test/chat-display-plan.test.ts)
//
// A fixture is a recorded chat made safe to commit: `bun scripts/chat-sim.ts --replay
// ~/.acpmux/sessions/<id> --from A --to B --sanitize test/fixtures/chat-display-plan/NAME.ndjson`.
// The plans are the contract the iPhone's renderer is held to (cmux-tui/crates/cmux-chat-plan reads
// the same files): change one only by running --update after the pane itself changed.
import { existsSync, readdirSync, readFileSync, writeFileSync } from "node:fs";
import { basename, join } from "node:path";

const strings = (await import("../src/agent-session/acpmux/generated/strings.json")).default;
(globalThis as { __cmuxPaneStrings?: unknown }).__cmuxPaneStrings ??= strings;
const { readRecords } = await import("../src/agent-session/acpmux/sim/records");
const { macDisplayPlan } = await import("../src/agent-session/acpmux/sim/displayPlan");

export const FIXTURES = join(import.meta.dir, "../test/fixtures/chat-display-plan");

const args = process.argv.slice(2);
const flag = (name: string) => args.includes(name);
const value = (name: string) => {
  const at = args.indexOf(name);
  return at >= 0 ? args[at + 1] : undefined;
};
const names = args.filter((arg, at) => !arg.startsWith("--") && args[at - 1] !== "--family");

const planPath = (name: string) => join(FIXTURES, `${name}.plan.json`);
const fixtureNames = () =>
  readdirSync(FIXTURES)
    .filter((file) => file.endsWith(".ndjson"))
    .map((file) => basename(file, ".ndjson"))
    .sort();

function planOf(name: string, family?: string) {
  const known = existsSync(planPath(name)) ? JSON.parse(readFileSync(planPath(name), "utf8")).family : undefined;
  return macDisplayPlan(readRecords(join(FIXTURES, `${name}.ndjson`)), { family: family ?? known });
}

// Two spaces, as the repo's formatter writes JSON; --check compares the parsed plans, so a
// formatter that lays a file out otherwise never fails it.
const text = (plan: unknown) => `${JSON.stringify(plan, null, 2)}\n`;
const canonical = (plan: unknown) => JSON.stringify(plan);

if (flag("--update")) {
  for (const name of names.length ? names : fixtureNames()) {
    writeFileSync(planPath(name), text(planOf(name, value("--family"))));
    console.log(`wrote ${planPath(name)}`);
  }
} else if (flag("--check")) {
  let stale = 0;
  for (const name of fixtureNames()) {
    const want = existsSync(planPath(name)) ? JSON.parse(readFileSync(planPath(name), "utf8")) : undefined;
    if (canonical(want) !== canonical(JSON.parse(JSON.stringify(planOf(name))))) {
      stale++;
      console.log(`${name}: the pane draws another plan now; run bun scripts/chat-display-plan.ts --update ${name}`);
    }
  }
  process.exit(stale ? 1 : 0);
} else {
  const file = names[0];
  if (!file) throw new Error("usage: chat-display-plan.ts FIXTURE.ndjson [--family F] [--open] | --update | --check");
  const plan = macDisplayPlan(readRecords(file), { family: value("--family") });
  for (const row of flag("--open") ? plan.open : plan.closed) {
    const said = (row.label ?? row.text ?? "").slice(0, 60).replace(/\n/g, " ");
    const open = row.open === undefined ? "" : row.open ? " [open]" : " [closed]";
    console.log(`${row.kind.padEnd(16)} ${row.id.slice(0, 36).padEnd(36)} ${said}${open}`);
    for (const stretch of row.stretches ?? []) {
      if (stretch.fold) console.log(`  run: ${stretch.label}${stretch.open ? " [open]" : " [closed]"}`);
      if (stretch.items) console.log(`    ${stretch.items.length} calls`);
      for (const group of stretch.groups ?? [])
        console.log(
          `  ${stretch.fold ? "  " : ""}${group.type}${group.kind ? `:${group.kind}` : ""} ${group.label.slice(0, 60)}${group.open ? " [open]" : " [closed]"} (${group.items.length})`,
        );
    }
  }
}
