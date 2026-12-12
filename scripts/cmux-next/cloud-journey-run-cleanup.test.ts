import { describe, expect, test } from "bun:test";
import { autoMachineName, finishedRunMachines, githubRunDone, journeyRunSuffix, ownNamedMachines, staleJourneyMachines } from "./cloud-journey";

// 2026-11-30: the production journey team sat at 20 of 20 machines while the time sweep still waited out each
// leftover's SHORT_JOURNEY_MS, and 3 of a day's 33 red runs failed on the full team. A CI run's machines now name the
// run, so the next run deletes a finished run's leftovers at once, and the workflow's always() step deletes its own.
describe("a journey run's machines name the run, and a finished run's are leftovers", () => {
  const ci = { GITHUB_ACTIONS: "true", GITHUB_RUN_ID: "46586753720", GITHUB_RUN_ATTEMPT: "2" };

  test("journeyRunSuffix: ` gh<run>-<attempt>` in Actions, nothing outside", () => {
    expect(journeyRunSuffix(ci)).toBe(" gh46586753720-2");
    expect(journeyRunSuffix({ ...ci, GITHUB_RUN_ATTEMPT: "" })).toBe(" gh46586753720-1");
    expect(journeyRunSuffix({})).toBe("");
    expect(journeyRunSuffix({ ...ci, GITHUB_ACTIONS: "" })).toBe("");
    expect(journeyRunSuffix({ ...ci, GITHUB_RUN_ID: "12; rm -rf /" })).toBe("");
  });

  test("ownNamedMachines and the time sweep read the run-named names as before", () => {
    const tag = "jr-mwzf7mv7";
    const base = `${autoMachineName(tag, false)}${journeyRunSuffix(ci)}`;
    const long = `${autoMachineName(tag, true)}${journeyRunSuffix(ci)}`;
    const rows = [
      { id: "vm_a", name: base, status: "running" },
      { id: "vm_b", name: `${base} gateway`, status: "running" },
      { id: "vm_c", name: `${long} cold`, status: "paused" },
      { id: "vm_d", name: `${autoMachineName("jr-other", false)}${journeyRunSuffix(ci)}`, status: "paused" },
    ];
    expect(ownNamedMachines(rows, tag).map((r) => r.id)).toEqual(["vm_a", "vm_b", "vm_c"]);
    // A long run's name keeps LONG_JOURNEY_MS: 4 h after its tag the short bound has passed, the long one has not.
    const started = parseInt(tag.slice(3), 36);
    expect(staleJourneyMachines(rows.slice(0, 3), started + 4 * 3_600_000).map((m) => m.id)).toEqual(["vm_a", "vm_b"]);
  });

  test("finishedRunMachines: earlier attempts and finished runs only; a live or unread run keeps its machines", async () => {
    const name = (run: string, attempt: number, extra = "") => `cloud journey auto jr-mwzf7mv7 gh${run}-${attempt}${extra}`;
    const rows = [
      { id: "vm_done", name: name("100", 1), status: "paused" },
      { id: "vm_done_gw", name: name("100", 1, " gateway"), status: "running" },
      { id: "vm_live", name: name("200", 1), status: "running" },
      { id: "vm_unread", name: name("300", 1), status: "paused" },
      { id: "vm_mine_old", name: name("400", 1), status: "paused" },
      { id: "vm_mine", name: name("400", 2), status: "running" },
      { id: "vm_gone", name: name("100", 1), status: "deleting" },
      { id: "vm_other", name: "cloud journey jr-mwzf7mv7 gh100-1", status: "paused" },
      { id: "vm_person", name: "my machine gh100-1", status: "paused" },
    ];
    const asked: string[] = [];
    const runDone = async (run: string) => {
      asked.push(run);
      return run === "100" ? true : run === "200" ? false : null;
    };
    const got = await finishedRunMachines(rows, { run: "400", attempt: 2 }, runDone);
    expect(got.map((m) => m.id)).toEqual(["vm_done", "vm_done_gw", "vm_mine_old"]);
    // One read per run, never for this run.
    expect(asked).toEqual(["100", "200", "300"]);
  });

  test("githubRunDone: completed is done, in progress is not, anything else is unread", async () => {
    const env = { GH_TOKEN: "t0ken", GITHUB_REPOSITORY: "o/r" };
    const answer = (status: number, body: unknown) => (async () => new Response(JSON.stringify(body), { status })) as unknown as typeof fetch;
    expect(await githubRunDone("1", env, answer(200, { status: "completed" }))).toBe(true);
    expect(await githubRunDone("1", env, answer(200, { status: "in_progress" }))).toBe(false);
    expect(await githubRunDone("1", env, answer(200, { status: "queued" }))).toBe(false);
    // Another repository's run (cmux-platform's journey-live) is not this one's to judge.
    expect(await githubRunDone("1", env, answer(404, {}))).toBe(null);
    expect(await githubRunDone("1", env, answer(403, {}))).toBe(null);
    expect(await githubRunDone("1", {}, answer(200, { status: "completed" }))).toBe(null);
  });
});
