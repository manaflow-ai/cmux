// A ratchet row whose count fell below its baseline (a "shrink") fails on a pull request and locally, so the PR
// that paid debt down lowers its own row. On a base run (a feat-cmux-next push, the post-merge batch: any GitHub
// event but pull_request) it only warns: the merged tree broke nothing, and failing it base-reds the branch and costs
// a fix PR. cmux#75876, #75873, #75895 and #75862 were four such fixes on 2026-12-06; growth still fails everywhere.

/**
 * True when a shrink should fail this run: locally (no GitHub event) and on a pull request.
 * @param {Record<string, string | undefined>} [env]
 * @returns {boolean}
 */
export function shrinkFails(env = process.env) {
  const event = env.GITHUB_EVENT_NAME;
  return !event || event === "pull_request" || event === "pull_request_target";
}

/**
 * Print SHRANK lines (already headed by the caller) as a warning on a base run; returns whether they fail.
 * @param {string} name
 * @param {readonly string[]} shrank
 * @param {Record<string, string | undefined>} [env]
 * @returns {boolean}
 */
export function shrinkVerdict(name, shrank, env = process.env) {
  if (!shrank.length) return false;
  if (shrinkFails(env)) return true;
  console.error(`::warning title=${name} (baseline can shrink)::a base run warns; lower the row in a PR`);
  return false;
}

/**
 * Split ERRORS into the shrink lines (they start "baseline can shrink") and the rest.
 * @param {readonly string[]} errors
 * @returns {{ shrink: string[], other: string[] }}
 */
export function splitShrink(errors) {
  const shrink = errors.filter((e) => e.startsWith("baseline can shrink"));
  return { shrink, other: errors.filter((e) => !e.startsWith("baseline can shrink")) };
}
