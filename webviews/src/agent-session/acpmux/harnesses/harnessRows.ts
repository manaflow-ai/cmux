// The Harnesses page's rows (cx-uj5g8): every harness the model catalog names and every one acpmux
// found on this Mac, each with its state here. The installed ones first, then the rest, each in
// the catalog's order: a sign-in check that answers later changes a row's state, never its place.
import { type HarnessHealth, type HarnessVerdict, needsLogin } from "../harnessHealthNoticeModel";
import type { AcpmuxSnapshot } from "../model";
import type { PickerCatalog } from "../modelCatalogData";
import { withNetworkRetry } from "./installRetry";

export type HarnessStatus = "ready" | "signIn" | "unavailable" | "notInstalled" | "checking";

/// npm where this machine has it (an npm setup keeps its channel), else the vendor's own installer,
/// which needs no Node. Bash ships with macOS; pipefail (``withNetworkRetry``) preserves a failed
/// download's exit status even when the installer reading the empty pipe exits successfully. The
/// explicit shell also works when the user's login shell is fish. A network that drops during the
/// install is waited for, and the install runs again by itself (first-run finding 6); `probe` is
/// the server whose answer means the network is back.
const npmOrNative = (npmPackage: string, native: string, probe: string) =>
  withNetworkRetry(
    // l10n-allow: a shell command Install runs, never shown as text
    `if command -v npm >/dev/null 2>&1; then npm install -g ${npmPackage}; else ${native}; fi`,
    { probeUrl: probe },
  );

// These profiles are separate model routes on the same OpenCode installation.
const openCodeInstall = npmOrNative("opencode-ai", "curl -fsSL https://opencode.ai/install | bash", "https://opencode.ai");

// The CLI and its adapter must both be available to the login shell. npm's engine
// check fails here, with the required Node version, instead of at the first chat.
const npmAgent = (packages: string) =>
  withNetworkRetry(
    // Both CLIs need Node at runtime. Bootstrap it with Homebrew on a fresh Mac.
    `if ! command -v npm >/dev/null 2>&1; then
       if command -v brew >/dev/null 2>&1; then brew install node || exit $?;
       else echo "Install Node.js with npm from https://nodejs.org and retry." >&2; exit 1; fi
     fi
     npm install -g --engine-strict ${packages}`,
    { probeUrl: "https://registry.npmjs.org" },
  );

/// The command that installs a harness's CLI, run in place by Install (the rest open their setup
/// page). Keyed by the acpmux harness id.
export const INSTALL_COMMANDS: Readonly<Record<string, string>> = {
  claude: npmOrNative(
    "@anthropic-ai/claude-code",
    "curl -fsSL https://claude.ai/install.sh | bash",
    "https://claude.ai",
  ),
  // No tty here: never ask to start Codex or to remove another install.
  codex: npmOrNative(
    "@openai/codex",
    "curl -fsSL https://chatgpt.com/codex/install.sh | CODEX_NON_INTERACTIVE=1 sh",
    "https://chatgpt.com",
  ),
  muse: withNetworkRetry("curl -fsSL https://dev.meta.ai/install.sh | bash", { probeUrl: "https://dev.meta.ai" }),
  opencode: openCodeInstall,
  "github-copilot": openCodeInstall,
  openrouter: openCodeInstall,
  prime: withNetworkRetry("curl -fsSL https://app.primeintellect.ai/prime-agent/install.sh | sh", {
    probeUrl: "https://app.primeintellect.ai",
  }),
  omp: withNetworkRetry("curl -fsSL https://omp.sh/install | sh", { probeUrl: "https://omp.sh" }),
  pi: npmAgent("@earendil-works/pi-coding-agent pi-acp"),
  deepseek: npmAgent("@deepseek-ai/dsh"),
  cursor: withNetworkRetry("curl -fsSL https://cursor.com/install | bash", { probeUrl: "https://cursor.com" }),
  hermes: withNetworkRetry(
    "curl -fsSL https://raw.githubusercontent.com/NousResearch/hermes-agent/main/scripts/install.sh | bash -s -- --non-interactive",
    { probeUrl: "https://raw.githubusercontent.com" },
  ),
  gemini: npmOrNative("@google/gemini-cli", "brew install gemini-cli", "https://registry.npmjs.org"),
  // Google's own Antigravity CLI installer: puts `agy` in ~/.local/bin (acpmux harness_install.rs).
  antigravity: withNetworkRetry(
    // l10n-allow: a shell command Install runs, never shown as text
    "curl -fsSL https://antigravity.google/cli/install.sh | bash",
    { probeUrl: "https://antigravity.google" },
  ),
  openclaw: npmOrNative(
    "openclaw",
    "curl -fsSL https://openclaw.ai/install.sh | bash -s -- --no-prompt --no-onboard",
    "https://openclaw.ai",
  ),
  grok: withNetworkRetry(
    // l10n-allow: a shell command Install runs, never shown as text
    "curl -fsSL https://x.ai/cli/unified/install.sh | bash",
    { probeUrl: "https://x.ai" },
  ),
  kiro: withNetworkRetry(
    // l10n-allow: a shell command Install runs, never shown as text
    "curl -fsSL https://cli.kiro.dev/install | bash -s -- --force",
    { probeUrl: "https://cli.kiro.dev" },
  ),
};

// These CLIs can be installed before acpmux has a profile or a non-interactive
// auth check. Keep their setup available even on hosts without a login field.
export const SETUP_COMMANDS: Readonly<Record<string, string>> = {
  muse: "muse login",
  "muse-code": "muse login",
  grok: "grok login",
  prime: "prime-agent",
  pi: "pi",
  deepseek: "dsh web",
  kiro: "kiro-cli login",
  openclaw: "openclaw onboard",
  cursor: "cursor-agent login",
  hermes: "hermes model",
  omp: "omp login",
  "github-copilot": "opencode auth login",
  openrouter: "opencode auth login",
};

export type HarnessRow = {
  /** The id acpmux runs it under (`chat.new`'s harness, `harness.health`'s id). */
  harness: string;
  name: string;
  /** The brand its mark draws. */
  mark: string;
  status: HarnessStatus;
  /** Why it is unavailable, as acpmux said it. */
  detail?: string;
  /** The command that signs it in. */
  login?: string;
  /** Its install and setup page. */
  docsUrl?: string;
  /** The command that installs it, run in place. */
  install?: string;
  /** The harness this row needs before it can run (Chief needs Claude Code): its install, sign-in and
   * checks are that harness's, and the row's own state is that harness's. */
  needs?: { harness: string; name: string };
};

/** acpmux's family of the built-in Chief harness (acpmux `CHIEF_FAMILY`). */
const CHIEF_FAMILY = "chief";
/** The Chief's own Claude routes: with one configured the Chief answers through it (optchat-chief
 * `host::default_harness`), so its row is left as acpmux reports it. */
const CHIEF_ROUTES = ["claude-cr", "claude-sr2"];
/** The harness a Chief answers through when no route is configured: the person's own Claude Code. */
const CHIEF_AGENT = "claude";

/// The Chief row as what it answers through, Claude Code (first-run findings row 7: "Chief: Ready" on a
/// Mac with no Claude Code while Chief refused every message). Ready only when Claude Code is; else
/// Claude Code's own fix: install it, or sign in to it. Its row is the evidence, so a check that has not
/// answered leaves Chief checking too.
function chiefRow(chief: HarnessRow, agent: HarnessRow): HarnessRow {
  const needs = { harness: agent.harness, name: agent.name };
  const { detail: _detail, login: _login, install: _install, docsUrl: _docs, ...base } = chief;
  return {
    ...base,
    status: agent.status,
    needs,
    ...(agent.detail ? { detail: agent.detail } : {}),
    ...(agent.login ? { login: agent.login } : {}),
    ...(agent.install ? { install: agent.install } : {}),
    ...(agent.docsUrl ? { docsUrl: agent.docsUrl } : {}),
  };
}

/// A row's state from acpmux's one verdict (harness_health/verdict.rs), as the picker and Settings read it.
function verdictStatus(verdict: HarnessVerdict, unavailable: string | undefined): HarnessStatus {
  if (verdict === "missing") return "notInstalled";
  if (verdict === "installed-signed-out") return "signIn";
  return unavailable ? "unavailable" : "ready";
}

export function harnessRows(
  catalog: PickerCatalog,
  acpmux: AcpmuxSnapshot["catalog"],
  health: Readonly<Record<string, HarnessHealth | undefined>>,
  /** acpmux has not answered yet: a harness it has not listed is not known to be missing. */
  checking = false,
): HarnessRow[] {
  const rows = catalog.harnesses
    // A routing entry (a terminal harness) is not something to connect.
    .filter((entry) => entry.pickable || !entry.installed)
    .map((entry): HarnessRow => {
      const harness = entry.acpmuxHarness ?? entry.id;
      const checked = health[harness];
      // Health carries the account-home-qualified command; catalog auth.login
      // is the unqualified fallback while health has not answered.
      const login =
        checked?.login?.trim() ||
        acpmux.find((candidate) => candidate.id === harness)?.auth?.login ||
        (!entry.endpoint ? SETUP_COMMANDS[harness] : undefined);
      const verdict = checked?.verdict;
      const status: HarnessStatus = verdict
        ? verdictStatus(verdict, entry.unavailable)
        : !entry.installed
          ? checking
            ? "checking"
            : "notInstalled"
          : !checked
            ? "checking"
            : needsLogin(checked.auth)
              ? "signIn"
              : // Ready only on evidence of a sign-in: an answer without one (no `auth`, unknown, or a
                // state this page does not know) is not ready, and the row offers its fix instead.
                checked.auth !== "signedIn" || entry.unavailable
                ? "unavailable"
                : "ready";
      return {
        harness,
        name: entry.name,
        mark: entry.brand ?? harness,
        status,
        ...(status === "unavailable" && entry.unavailable ? { detail: entry.unavailable } : {}),
        ...(login ? { login } : {}),
        ...(entry.docsUrl ? { docsUrl: entry.docsUrl } : {}),
        ...(INSTALL_COMMANDS[harness] ? { install: INSTALL_COMMANDS[harness] } : {}),
      };
    });
  // Group by installation, not asynchronously resolved health, so a check never moves a row.
  const installed = new Set(
    catalog.harnesses.filter((entry) => entry.installed).map((entry) => entry.acpmuxHarness ?? entry.id),
  );
  const chief = catalog.harnesses.find((entry) => entry.family === CHIEF_FAMILY);
  const agent = rows.find((row) => row.harness === CHIEF_AGENT);
  const routed = acpmux.some((entry) => CHIEF_ROUTES.includes(entry.id));
  const shown =
    chief && agent && !routed
      ? rows.map((row) => (row.harness === (chief.acpmuxHarness ?? chief.id) ? chiefRow(row, agent) : row))
      : rows;
  return [...shown.filter((row) => installed.has(row.harness)), ...shown.filter((row) => !installed.has(row.harness))];
}
