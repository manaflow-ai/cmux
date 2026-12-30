// The Harnesses page's rows (cx-uj5g8): every harness the model catalog names and every one acpmux
// found on this Mac, each with its state here. The installed ones first, then the rest, each in
// the catalog's order: a sign-in check that answers later changes a row's state, never its place.
import { type HarnessHealth, type HarnessVerdict, needsLogin } from "../harnessHealthNoticeModel";
import { loginFor } from "../localAccountSignIn";
import type { AcpmuxSnapshot } from "../model";
import type { PickerCatalog } from "../modelCatalogData";
import { withNetworkRetry } from "./installRetry";

export type HarnessStatus = "ready" | "signIn" | "unavailable" | "notInstalled" | "checking";

/// Keep the script private to this attempt. A pipe can run a partial script before curl
/// reports a dropped connection, then run those steps again on retry. Only fixed commands
/// from INSTALL_COMMANDS reach this helper.
function vendorScript(url: string, interpreter: string): string {
  // l10n-allow: shell command, never displayed
  return [
    "(",
    `file=$(mktemp "\${TMPDIR:-/tmp}/cmux-installer.XXXXXX") || exit 1`,
    `cleanup() { rm -f "$file"; }`,
    "trap cleanup EXIT",
    `curl -fsSL ${url} > "$file" && ${interpreter} < "$file"`,
    ")",
  ].join("\n");
}

/// Probe the executable in the prefix npm just wrote. A different copy on PATH
/// can mask a failed postinstall. These package and program names are fixed below.
function npmInstall(packages: string, program: string): string {
  // l10n-allow: fixed shell command
  return `npm install -g ${packages} && prefix=$(npm prefix -g) && [[ "$prefix" = /* ]] && "$prefix/bin/${program}" --version`;
}

/// Keep an existing npm setup on its channel, otherwise use the native installer.
/// The probe tells withNetworkRetry when the installer's server is reachable again.
const npmOrNative = (program: string, npmPackage: string, native: string, probe: string) =>
  withNetworkRetry(
    // l10n-allow: a shell command Install runs, never shown as text
    `if command -v npm >/dev/null 2>&1; then ${npmInstall(npmPackage, program)}; else ${native}; fi`,
    { probeUrl: probe },
  );

const nativeAgent = (url: string, shell: string) =>
  withNetworkRetry(vendorScript(url, shell), { probeUrl: new URL(url).origin });

/// Node for a Mac with no npm, from nodejs.org itself (install sweep 2026-12-13: `brew install node`
/// fails on a Mac without Homebrew, and installing Homebrew needs an admin prompt Install cannot
/// show). The current LTS for this Mac's CPU, its archive checked against the release's
/// SHASUMS256.txt, unpacked into ~/.local/share/cmux-node (`current` links the version in use).
/// It leaves `node_bin` set to Node's bin folder, first on PATH for the rest of the install.
const NODE_HOME = "$HOME/.local/share/cmux-node";
// l10n-allow: a shell command Install runs, never shown as text
const nodeBootstrap = [
  // cmux's own Node: fetched once, then reused; leaves `node_bin` first on PATH.
  "cmux_node() {",
  `  node_bin="${NODE_HOME}/current/bin"`,
  `  if [ ! -x "$node_bin/npm" ]; then`,
  `    case "$(uname -m)" in arm64|aarch64) node_arch=arm64 ;; x86_64) node_arch=x64 ;; *) echo "cmux-install: no Node build for this CPU" >&2; exit 1 ;; esac`,
  `    node_tmp=$(mktemp -d "\${TMPDIR:-/tmp}/cmux-node.XXXXXX") || exit 1`,
  `    curl -fsSL https://nodejs.org/dist/index.tab -o "$node_tmp/index.tab" || exit $?`,
  // The first release whose `lts` column (10th) names a line: the current LTS.
  `    node_version=$(cut -f1,10 "$node_tmp/index.tab" | sed 1d | grep -v -e "-$" | sed -n 1p | cut -f1)`,
  `    case "$node_version" in v[0-9]*) ;; *) echo "cmux-install: nodejs.org named no LTS release" >&2; exit 1 ;; esac`,
  `    node_name="node-$node_version-darwin-$node_arch"`,
  `    curl -fsSL "https://nodejs.org/dist/$node_version/$node_name.tar.gz" -o "$node_tmp/$node_name.tar.gz" || exit $?`,
  `    curl -fsSL "https://nodejs.org/dist/$node_version/SHASUMS256.txt" -o "$node_tmp/SHASUMS256.txt" || exit $?`,
  `    node_want=$(grep -e "  $node_name.tar.gz$" "$node_tmp/SHASUMS256.txt" | cut -d " " -f1)`,
  `    node_got=$(shasum -a 256 "$node_tmp/$node_name.tar.gz" | cut -d " " -f1)`,
  `    if [ -z "$node_want" ] || [ "$node_want" != "$node_got" ]; then echo "cmux-install: the Node archive did not match its checksum" >&2; exit 1; fi`,
  `    mkdir -p "${NODE_HOME}" && tar -xzf "$node_tmp/$node_name.tar.gz" -C "${NODE_HOME}" || exit $?`,
  `    ln -sfn "${NODE_HOME}/$node_name" "${NODE_HOME}/current" || exit $?`,
  `    rm -rf "$node_tmp"`,
  "  fi",
  `  export PATH="$node_bin:$PATH"`,
  "}",
  "node_bin=",
  "command -v npm >/dev/null 2>&1 || cmux_node",
].join("\n");

/// When `spec`'s `engines.node` is a range this Mac's Node misses (dsh 0.3.0-rc.2 needs
/// `^24.22.3 || >=26.13.1`; the person's Homebrew Node was 26.9.0, 2026-12-14), the install uses
/// cmux's own Node instead, checked with the semver npm itself ships.
function nodeFor(spec: string): string {
  // l10n-allow: a shell command Install runs, never shown as text
  return [
    `node_range=$(npm view ${spec} engines.node 2>/dev/null | tail -n 1)`,
    `node_fits() { [ -z "$node_range" ] || node -e "try { process.exit(require(process.argv[1]).satisfies(process.version, process.argv[2], { includePrerelease: true }) ? 0 : 1) } catch { process.exit(1) }" "$(npm root -g)/npm/node_modules/semver" "$node_range"; }`,
    `if ! node_fits; then [ -n "$node_bin" ] || cmux_node; node_fits || { echo "cmux-install: Node $(node --version) does not meet $node_range, which ${spec} needs" >&2; exit 1; }; fi`,
  ].join("\n");
}

/// After an install that used cmux's own Node, puts launchers for `programs` in ~/.local/bin, which
/// acpmux and the login shell search. Each starts its program with that Node first on PATH: an npm
/// program starts with `env node`, and another Node earlier on PATH may not meet its range. Node
/// itself is never linked there: it would shadow the person's own Node in their shell.
function linkFromNode(programs: readonly string[]): string {
  const names = programs.join(" ");
  // l10n-allow: a shell command Install runs, never shown as text
  return ` && { [ -z "$node_bin" ] || { mkdir -p "$HOME/.local/bin" && for p in ${names}; do { echo "#!/bin/sh"; echo "PATH=\\"$node_bin:\\$PATH\\" exec \\"$prefix/bin/$p\\" \\"\\$@\\""; } > "$HOME/.local/bin/$p" && chmod 755 "$HOME/.local/bin/$p" || exit $?; done; }; }`;
}

/// An npm-installed harness: npm wherever it is, else Node from nodejs.org first (nodeBootstrap).
/// `engines`: the package spec whose `engines.node` the Node must meet (nodeFor).
const EMPTY_STRINGS: readonly string[] = [];
const EMPTY_NODE_OPTS: { strict?: boolean; also?: readonly string[]; engines?: string } = {};

function nodeAgent(
  packages: string,
  program: string,
  {
    strict = true,
    also = EMPTY_STRINGS,
    engines,
  }: { strict?: boolean; also?: readonly string[]; engines?: string } = EMPTY_NODE_OPTS,
) {
  const install = npmInstall((strict ? "--engine-strict " : "") + packages, program);
  let adapter = "";
  for (let i = 0; i < also.length; i += 1) adapter += ` && test -x "$prefix/bin/${also[i]!}"`;
  const node = engines ? `${nodeBootstrap}\n${nodeFor(engines)}` : nodeBootstrap;
  const linked = also.length === 0 ? [program] : [program, ...also];
  return withNetworkRetry(`${node}\n${install}${adapter}${linkFromNode(linked)}`, {
    probeUrl: "https://registry.npmjs.org",
  });
}

/// The agent on Ollama's models ships in cmux (acpmux `ollama.rs`), so Install adds only Ollama and
/// never touches one that is here. On a Mac this is Ollama's own app from
/// its own download, not its install.sh: that script ends a running Ollama, deletes the app it
/// finds, and can stop at a sudo prompt Install cannot show.
const ollamaApp = [
  `if ! command -v ollama >/dev/null 2>&1 && [ ! -x "\${OLLAMA_APP:=/Applications/Ollama.app}/Contents/Resources/ollama" ]; then`,
  `  if [ "$(uname -s)" = Darwin ]; then`,
  `    ollama_tmp=$(mktemp -d "\${TMPDIR:-/tmp}/cmux-ollama.XXXXXX") || exit 1`,
  // The install runs in its own subshell: a failed download or unpack leaves nothing behind.
  `    ollama_clean() { rm -rf "$ollama_tmp"; }`,
  "    trap ollama_clean EXIT",
  `    curl -fsSL https://ollama.com/download/Ollama-darwin.zip -o "$ollama_tmp/Ollama.zip" || exit $?`,
  `    unzip -q "$ollama_tmp/Ollama.zip" -d "$ollama_tmp" || exit $?`,
  `    if ! mv "$ollama_tmp/Ollama.app" "$OLLAMA_APP" 2>/dev/null; then`,
  `      OLLAMA_APP="$HOME/Applications/Ollama.app"`,
  `      mkdir -p "$HOME/Applications" && mv "$ollama_tmp/Ollama.app" "$OLLAMA_APP" || exit $?`,
  "    fi",
  `    mkdir -p "$HOME/.local/bin" && ln -sfn "$OLLAMA_APP/Contents/Resources/ollama" "$HOME/.local/bin/ollama" || exit $?`,
  "  else",
  `    ${vendorScript("https://ollama.com/install.sh", "sh")} || exit $?`,
  "  fi",
  "fi",
].join("\n");
const ollamaInstall = withNetworkRetry(
  // l10n-allow: a shell command Install runs, never shown as text
  ["(", ollamaApp, ")"].join("\n"),
  { probeUrl: "https://ollama.com" },
);

const copilotInstall = nodeAgent("@github/copilot", "copilot");
const openCodeInstall = npmOrNative(
  "opencode",
  "opencode-ai",
  vendorScript("https://opencode.ai/install", "bash"),
  "https://opencode.ai",
);

/// The command that installs a harness's CLI, run in place by Install (the rest open their setup
/// page). Keyed by the acpmux harness id.
export const INSTALL_COMMANDS: Readonly<Record<string, string>> = {
  claude: npmOrNative(
    "claude",
    "@anthropic-ai/claude-code",
    vendorScript("https://claude.ai/install.sh", "bash"),
    "https://claude.ai",
  ),
  // No tty here: never ask to start Codex or to remove another install.
  codex: npmOrNative(
    "codex",
    "@openai/codex",
    vendorScript("https://chatgpt.com/codex/install.sh", "CODEX_NON_INTERACTIVE=1 sh"),
    "https://chatgpt.com",
  ),
  muse: nativeAgent("https://dev.meta.ai/install.sh", "bash"),
  "muse-code": nativeAgent("https://dev.meta.ai/install.sh", "bash"),
  opencode: openCodeInstall,
  "github-copilot": openCodeInstall,
  openrouter: openCodeInstall,
  ollama: ollamaInstall,
  // Use the same pinned launch profiles as Settings. In particular, installing the
  // global "kimi" executable alone would identify it as Kimi CLI (Legacy).
  "kimi-code": "cmux harness add kimi-code --registry",
  "qwen-code": "cmux harness add qwen-code --registry",
  // Factory signs in through its terminal UI, so it needs droid on PATH.
  "factory-droid": nodeAgent("droid", "droid"),
  "github-copilot-cli": copilotInstall,
  copilot: copilotInstall,
  // Google ships Gemini CLI through npm (and Homebrew): Node from nodejs.org when npm is missing.
  gemini: nodeAgent("@google/gemini-cli", "gemini", { strict: false }),
  // Every dsh release is a prerelease, so only its dist-tag names one (npm's `*` matches none).
  deepseek: nodeAgent("@deepseek-ai/dsh@latest", "dsh", { engines: "@deepseek-ai/dsh@latest" }),
  prime: nativeAgent("https://app.primeintellect.ai/prime-agent/install.sh", "sh"),
  omp: nativeAgent("https://omp.sh/install", "sh"),
  hermes: nativeAgent(
    "https://raw.githubusercontent.com/NousResearch/hermes-agent/main/scripts/install.sh",
    // The browser (Chromium, 191 MB) and computer use (cua-driver) are optional: `hermes pm
    // install` adds them later.
    "bash -s -- --non-interactive --skip-browser --skip-computer-use",
  ),
  pi: nodeAgent("@earendil-works/pi-coding-agent pi-acp", "pi", { also: ["pi-acp"] }),
  // Google's own Antigravity CLI installer: puts `agy` in ~/.local/bin (acpmux harness_install.rs).
  antigravity: withNetworkRetry(
    // l10n-allow: a shell command Install runs, never shown as text
    vendorScript("https://antigravity.google/cli/install.sh", "bash"),
    { probeUrl: "https://antigravity.google" },
  ),
  // OpenClaw's own installer needs Homebrew (and installs it, behind an admin prompt): npm instead,
  // with Node from nodejs.org when it is missing. `openclaw onboard` then starts its Gateway.
  openclaw: nodeAgent("openclaw", "openclaw", { strict: false, engines: "openclaw@latest" }),
  cursor: withNetworkRetry(vendorScript("https://cursor.com/install", "bash"), { probeUrl: "https://cursor.com" }),
  grok: withNetworkRetry(
    // l10n-allow: a shell command Install runs, never shown as text
    vendorScript("https://x.ai/cli/unified/install.sh", "bash"),
    { probeUrl: "https://x.ai" },
  ),
  kiro: withNetworkRetry(
    // l10n-allow: a shell command Install runs, never shown as text
    vendorScript("https://cli.kiro.dev/install", "bash -s -- --force"),
    { probeUrl: "https://cli.kiro.dev" },
  ),
};

export const setupHarnesses = new Set([
  "muse",
  "muse-code",
  "grok",
  "prime",
  "pi",
  "deepseek",
  "kiro",
  "openclaw",
  "cursor",
  "hermes",
  "omp",
  "github-copilot",
  "openrouter",
  "ollama",
  "copilot",
  "github-copilot-cli",
]);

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
const CHIEF_ROUTES = new Set(["claude-cr", "claude-sr2"]);
/** The harness a Chief answers through when no route is configured: the person's own Claude Code. */
const CHIEF_AGENT = "claude";
const EMPTY_CATALOG: AcpmuxSnapshot["catalog"] = [];

/// The Chief row as what it answers through, Claude Code (first-run findings row 7: "Chief: Ready" on a
/// Mac with no Claude Code while Chief refused every message). Ready only when Claude Code is; else
/// Claude Code's own fix: install it, or sign in to it. Its row is the evidence, so a check that has not
/// answered leaves Chief checking too.
function chiefRow(chief: HarnessRow, agent: HarnessRow): HarnessRow {
  const needs = { harness: agent.harness, name: agent.name };
  const { detail: _detail, login: _login, install: _install, docsUrl: _docs, ...base } = chief;
  const row: HarnessRow = { ...base, status: agent.status, needs };
  if (agent.detail) row.detail = agent.detail;
  if (agent.login) row.login = agent.login;
  if (agent.install) row.install = agent.install;
  if (agent.docsUrl) row.docsUrl = agent.docsUrl;
  return row;
}

/// A row's state from acpmux's one verdict (harness_health/verdict.rs), as the picker and Settings read it.
function verdictStatus(verdict: HarnessVerdict, unavailable: string | undefined): HarnessStatus {
  if (verdict === "missing") return "notInstalled";
  if (verdict === "installed-signed-out") return "signIn";
  return unavailable ? "unavailable" : "ready";
}

/// A failed launch can leave an installed, unpickable catalog row even after
/// discovery reports the binary missing. Only known installers can repair it.
export function missingInstaller(id: string, health: HarnessHealth | undefined): boolean {
  return health?.verdict === "missing" && Object.hasOwn(INSTALL_COMMANDS, id);
}

export function harnessRows(
  catalog: PickerCatalog,
  acpmux: AcpmuxSnapshot["catalog"],
  health: Readonly<Record<string, HarnessHealth | undefined>>,
  /** acpmux has not answered yet: a harness it has not listed is not known to be missing. */
  checking = false,
): HarnessRow[] {
  // Group by installation, not asynchronously resolved health, so a check never moves a row.
  const installed = new Set<string>();
  let chiefId: string | undefined;
  for (let i = 0; i < catalog.harnesses.length; i += 1) {
    const entry = catalog.harnesses[i]!;
    const id = entry.acpmuxHarness ?? entry.id;
    if (entry.installed) installed.add(id);
    if (chiefId === undefined && entry.family === CHIEF_FAMILY) chiefId = id;
  }
  const installedRows: HarnessRow[] = [];
  const otherRows: HarnessRow[] = [];
  let agent: HarnessRow | undefined;
  for (let i = 0; i < catalog.harnesses.length; i += 1) {
    const entry = catalog.harnesses[i]!;
    const harness = entry.acpmuxHarness ?? entry.id;
    // A routing entry (a terminal harness) is not something to connect.
    if (!entry.pickable && entry.installed && !missingInstaller(harness, health[harness])) continue;
    const checked = health[harness];
    // Health carries the account-home-qualified command; catalog auth.login
    // is the unqualified fallback while health has not answered.
    const login = checked?.login?.trim() || loginFor(EMPTY_CATALOG, acpmux, harness);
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
    const row: HarnessRow = { harness, name: entry.name, mark: entry.brand ?? harness, status };
    if (status === "unavailable" && entry.unavailable) row.detail = entry.unavailable;
    if (login) row.login = login;
    if (entry.docsUrl) row.docsUrl = entry.docsUrl;
    const install = INSTALL_COMMANDS[harness];
    if (install) row.install = install;
    if (agent === undefined && harness === CHIEF_AGENT) agent = row;
    if (installed.has(harness)) installedRows.push(row);
    else otherRows.push(row);
  }
  if (chiefId !== undefined && agent) {
    let routed = false;
    for (let i = 0; i < acpmux.length; i += 1) {
      if (CHIEF_ROUTES.has(acpmux[i]!.id)) {
        routed = true;
        break;
      }
    }
    if (!routed) {
      for (let i = 0; i < installedRows.length; i += 1) {
        if (installedRows[i]!.harness === chiefId) installedRows[i] = chiefRow(installedRows[i]!, agent);
      }
      for (let i = 0; i < otherRows.length; i += 1) {
        if (otherRows[i]!.harness === chiefId) otherRows[i] = chiefRow(otherRows[i]!, agent);
      }
    }
  }
  if (installedRows.length === 0) return otherRows;
  for (let i = 0; i < otherRows.length; i += 1) installedRows.push(otherRows[i]!);
  return installedRows;
}
