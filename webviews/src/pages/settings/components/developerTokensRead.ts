// The Developer card's read bound and its failure state, outside DeveloperTokensCard.tsx so that
// file exports only components (React Fast Refresh; scripts/check-refresh-exports.mjs).
import type { DeveloperTokensState } from "../ops";

/** How long the card says "Checking your tokens…" before it says the read did not finish, with Retry.
 * The host's read runs the CLI (`cmux token list`, 30 s per request, the process bounded at 60 s);
 * an answer that lands later still replaces the error. `againMs`: the first wait before a failed read
 * reads again by itself (doubling, at most a minute). An object so a test can shorten them. */
export const tokensReadBound = { ms: 20_000, againMs: 3_000 };

/** The card's state when the read gave none: the host did not answer in time, threw, or has no
 * state. Always a problem, so the card ends in an error with Retry, never "Checking". */
export function tokensReadFailure(code: "timeout" | "error", message: string): DeveloperTokensState {
  return {
    loading: false,
    problem: "failed",
    listError: { code: `tokens.read.${code}`, message },
    platform: null,
    team: null,
    tokens: [],
    canManageTeamTokens: false,
    githubRules: null,
    error: null,
  };
}
