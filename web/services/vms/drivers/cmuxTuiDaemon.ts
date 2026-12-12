import { dirname } from "node:path";
import { DEVBOX_WORK_HOME, DEVBOX_WORK_USER } from "../workUser";
import { cloudClientGrantRequired } from "../clientGrant";
import {
  LINUX_RELEASE_FILES_PREFIX,
  linuxReleaseTrustedKeys,
  verifyLinuxRelease,
  type LinuxRelease,
  type LinuxReleaseKey,
} from "./linuxRelease";
import {
  ProviderError,
  ProviderArtifactUnavailableError,
  type CmuxRemoteEndpoint,
  type ExecResult,
  type ProviderId,
} from "./types";

// cmux-tui is the ONE session daemon on every cmux Cloud machine
// (docs/cloud-cmux-tui-daemon.md). This module carries everything about it
// that is not provider-specific: the source resolution from the signed Linux
// release file, the sha256- and size-verified install command, the daemon command, and the enrollment
// flows, parameterized over a provider exec so freestyle.ts keeps only its
// transport mechanics: how the daemon process is supervised and how port 1337
// is reached from outside.

export function shellQuote(value: string): string {
  return `'${value.replace(/'/g, `'\\''`)}'`;
}

export const CMUX_TUI_PORT = 1337;
export const CMUX_TUI_SESSION = "cloud";
/**
 * Compatibility flag for machines whose listener still trusts the private
 * carrier. Grant-required images omit it and use the enrollment flow.
 */
export const CMUX_TUI_TRUSTED_CARRIER_ENV = "CMUX_TUI_REMOTE_WS_TRUSTED_CARRIER";
export const CMUX_TUI_TRUSTED_CARRIER_FLAG = "--remote-ws-trusted-carrier";
export const CMUX_TUI_INSTALL_TIMEOUT_MS = 5 * 60 * 1000;

/**
 * Terminals on a cmux Cloud machine run as the image's work user, never root:
 * coding agents refuse root outright (`claude --dangerously-skip-permissions`
 * exits before it starts), and root is one passwordless `sudo` away anyway.
 * The user, its home and the machine name are the image contract
 * (services/vms/workUser.ts); everything here is the runtime half.
 *
 * Machines created from an image baked before that contract have no such user
 * and carry their daemon, binary and state under /root. Every command below
 * therefore picks the layout ON the machine (cmuxTuiLayoutSelector) instead of
 * assuming one, so one driver serves both until the last legacy machine is
 * recreated.
 */
export const CMUX_CLOUD_USER = DEVBOX_WORK_USER;
export const CMUX_CLOUD_HOME = DEVBOX_WORK_HOME;
/** The home, and so the daemon user, of a machine from a pre-work-user image. */
export const CMUX_TUI_LEGACY_HOME = "/root";
export const CMUX_TUI_BINARY_PATH = `${CMUX_CLOUD_HOME}/.cmux/bin/cmux-tui`;
export const CMUX_TUI_LEGACY_BINARY_PATH = `${CMUX_TUI_LEGACY_HOME}/.cmux/bin/cmux-tui`;
/** Which layout the running daemon chose; a breadcrumb for operators, not an input. */
export const CMUX_TUI_LAYOUT_MARKER_PATH = "/etc/cmux/daemon-layout";

/** Returns the durable cmux-tui binary path for a daemon home. */
export function cmuxTuiBinaryPath(home: string): string {
  return `${home}/.cmux/bin/cmux-tui`;
}

/**
 * Shell that sets CMUX_TUI_USER, CMUX_TUI_HOME, CMUX_TUI_BIN and
 * CMUX_TUI_LAYOUT to the layout this machine can actually serve. The work user
 * is used only when it can do the job it promises: it exists, its home is
 * writable by it, and it really has passwordless sudo. Anything else (a legacy
 * image, a broken sudoers) is the root layout — a degraded but working machine
 * beats a crash-looping daemon or a session trapped unprivileged.
 *
 * Install, pin check, daemon launch and every driver-side `cmux-tui` call run
 * this same selector, so they can never disagree about where the binary and
 * the daemon's state live.
 */
export function cmuxTuiLayoutSelector(): string {
  const user = CMUX_CLOUD_USER;
  const home = CMUX_CLOUD_HOME;
  return (
    `if id -u ${user} >/dev/null 2>&1 && command -v setpriv >/dev/null 2>&1 && ` +
    `setpriv --reuid=${user} --regid=${user} --init-groups test -w ${home} 2>/dev/null && ` +
    `setpriv --reuid=${user} --regid=${user} --init-groups sudo -n true >/dev/null 2>&1; then ` +
    `CMUX_TUI_USER=${user}; CMUX_TUI_HOME=${home}; CMUX_TUI_LAYOUT=user; ` +
    `else CMUX_TUI_USER=root; CMUX_TUI_HOME=${CMUX_TUI_LEGACY_HOME}; CMUX_TUI_LAYOUT=root; fi; ` +
    `CMUX_TUI_BIN="$CMUX_TUI_HOME/.cmux/bin/cmux-tui"`
  );
}

/** Exit status of an agent command on a machine whose unprivileged work user is not usable. */
export const CMUX_TUI_EXIT_NO_WORK_USER = 83;

/**
 * The selector of every command that starts or talks to an agent (the keyed
 * acpmux start, its person_holds check; the API Worker copy in
 * backend/apps/api/src/cloud-acpmux-guest.ts layoutSelector). Same probes as
 * cmuxTuiLayoutSelector, but it fails closed: when the work user is not
 * usable it prints one clear line and exits CMUX_TUI_EXIT_NO_WORK_USER, and
 * never picks the root layout. No extra probe, so no extra latency.
 */
export function cmuxTuiAgentLayoutSelector(): string {
  const user = CMUX_CLOUD_USER;
  const home = CMUX_CLOUD_HOME;
  const line =
    `cmux: this machine's ${user} user is not usable (missing, no setpriv, home not writable or no passwordless sudo), ` +
    `and agents never run as root. Recreate the machine from a current image to repair it.`;
  return (
    `if id -u ${user} >/dev/null 2>&1 && command -v setpriv >/dev/null 2>&1 && ` +
    `setpriv --reuid=${user} --regid=${user} --init-groups test -w ${home} 2>/dev/null && ` +
    `setpriv --reuid=${user} --regid=${user} --init-groups sudo -n true >/dev/null 2>&1; then ` +
    `CMUX_TUI_USER=${user}; CMUX_TUI_HOME=${home}; CMUX_TUI_LAYOUT=user; ` +
    `else echo ${shellQuote(line)} >&2; exit ${CMUX_TUI_EXIT_NO_WORK_USER}; fi; ` +
    `CMUX_TUI_BIN="$CMUX_TUI_HOME/.cmux/bin/cmux-tui"`
  );
}

/**
 * Runs `cmux-tui <args>` as the daemon's own user, home and state dir. Every
 * driver-side call (status, enrollment, snapshots) goes through this: reading
 * the daemon's state as root when the daemon runs as the work user would find
 * an empty state dir and report a healthy machine as broken.
 */
export function cmuxTuiRunCommand(args: string): string {
  return `${cmuxTuiLayoutSelector()} && ${cmuxTuiAsDaemonUser(`"$CMUX_TUI_BIN" ${args}`)}`;
}

/**
 * Runs `command` as the daemon's user, via setpriv rather than runuser or su.
 * setpriv EXECs in place, so the daemon is the direct child of its supervisor:
 * signals reach it (runuser does not forward SIGTERM, so stopping the unit
 * SIGKILLed the daemon and left a shutdown record its next start rejected with
 * "shutdown outcome belongs to a different daemon lifecycle"), `pgrep -f`
 * matches one process instead of a wrapper with a lower pid, and no PAM
 * session is opened and closed for every probe.
 */
export function cmuxTuiAsDaemonUser(command: string, options?: { readonly exec?: boolean }): string {
  // `exec` has to prefix the whole chain, not sit inside it: as an argument to
  // env it would name a program called "exec".
  const run = options?.exec === true ? "exec " : "";
  return (
    `if [ "$CMUX_TUI_USER" = root ]; then ${run}env HOME="$CMUX_TUI_HOME" ${CMUX_TUI_DAEMON_TERMINAL_ENV} ${command}; ` +
    `else ${run}setpriv --reuid="$CMUX_TUI_USER" --regid="$CMUX_TUI_USER" --init-groups ` +
    `env HOME="$CMUX_TUI_HOME" USER="$CMUX_TUI_USER" LOGNAME="$CMUX_TUI_USER" SHELL=/bin/bash ${CMUX_TUI_DAEMON_TERMINAL_ENV} ${command}; fi`
  );
}

/**
 * One commit's Linux build: the daemon binary and its `cmux-tui-hook` helper,
 * both from the same release so the hook records a daemon of its own
 * generation writes into the journal. The sizes come from the signed release
 * file (resolveCmuxTuiSource) and the install checks them; a source built
 * from an unsigned manifest has none.
 */
export type CmuxTuiSource = {
  url: string;
  sha256: string;
  size?: number | null;
  commit: string;
  builtAt: string | null;
  hookUrl: string;
  hookSha256: string;
  hookSize?: number | null;
  /**
   * acpmux from the same commit (cloud-subagents-DESIGN.md B9), or null for a manifest
   * published before the artifacts workflow built it. Optional for fixtures; the bake
   * requires it (requireCmuxTuiAcpmux).
   */
  acpmuxUrl?: string | null;
  acpmuxSha256?: string | null;
  acpmuxSize?: number | null;
};

export const CMUX_TUI_LINUX_TARGET = "cmux-tui-x86_64-unknown-linux-musl";
export const CMUX_TUI_HOOK_LINUX_TARGET = "cmux-tui-hook-x86_64-unknown-linux-musl";
export const CMUX_TUI_ACPMUX_LINUX_TARGET = "cmux-tui-acpmux-x86_64-unknown-linux-musl";
/** The marker every cmux-owned coding-agent hook entry carries (agent_hook_install.rs COMMAND_MARKER). */
export const CMUX_TUI_HOOK_MARKER = "cmux-tui-journal-hook";
/** Coding agents whose hooks every machine ships with; `cmux-tui agent hook install` names them. */
export const CMUX_TUI_HOOK_PROVIDERS = ["claude", "codex"] as const;
export const CMUX_TUI_DEFAULT_MANIFEST_URL = "https://files.cmux.com/cmux-tui/latest/manifest.json";
const CMUX_TUI_MANIFEST_CACHE_MS = 5 * 60 * 1000;

/**
 * CMUX_VM_CMUX_TUI_MANIFEST_URL pins the image scripts (bake, verify, reachability,
 * BusyBox probe) to one commit's manifest
 * (`https://files.cmux.com/cmux-tui/<commit>/manifest.json`) instead of the rolling
 * `latest`; the server never installs cmux-tui, so a deployment ignores it. Nothing
 * else is configured by hand: the build and its sha256 come from the manifest the
 * artifacts workflow publishes.
 */
export function cmuxTuiManifestUrl(provider: ProviderId = "freestyle"): string {
  const url = process.env.CMUX_VM_CMUX_TUI_MANIFEST_URL?.trim() || CMUX_TUI_DEFAULT_MANIFEST_URL;
  if (!/^https:\/\//.test(url)) {
    throw new ProviderError(provider, "CMUX_VM_CMUX_TUI_MANIFEST_URL must be an https:// URL");
  }
  return url;
}

/** Parses an artifacts manifest into the Linux source; the binary URL is a sibling of the manifest. */
export function parseCmuxTuiManifest(
  manifestUrl: string,
  manifest: unknown,
  provider: ProviderId = "freestyle",
): CmuxTuiSource {
  const record = manifest && typeof manifest === "object" ? manifest as Record<string, unknown> : {};
  const commit = typeof record.commit === "string" ? record.commit : "";
  const binaries = record.binaries && typeof record.binaries === "object" ? record.binaries as Record<string, unknown> : {};
  const digest = (target: string): string => (typeof binaries[target] === "string" ? (binaries[target] as string).toLowerCase() : "");
  const sha256 = digest(CMUX_TUI_LINUX_TARGET);
  const hookSha256 = digest(CMUX_TUI_HOOK_LINUX_TARGET);
  const acpmuxSha256 = digest(CMUX_TUI_ACPMUX_LINUX_TARGET);
  if (!/^[0-9a-f]{40}$/.test(commit)) {
    throw new ProviderError(provider, `cmux-tui manifest at ${manifestUrl} has no commit`);
  }
  if (!/^[0-9a-f]{64}$/.test(sha256)) {
    throw new ProviderError(provider, `cmux-tui manifest at ${manifestUrl} has no ${CMUX_TUI_LINUX_TARGET} sha256 — publish artifacts from a main with the musl target`);
  }
  if (!/^[0-9a-f]{64}$/.test(hookSha256)) {
    throw new ProviderArtifactUnavailableError(provider, { manifestUrl, target: CMUX_TUI_HOOK_LINUX_TARGET });
  }
  const manifestLocation = new URL(manifestUrl);
  const manifestSuffix = "/manifest.json";
  if (!manifestLocation.pathname.endsWith(manifestSuffix)) {
    throw new ProviderError(provider, `cmux-tui manifest URL ${manifestUrl} does not end in /manifest.json`);
  }
  let artifactBasePath = manifestLocation.pathname.slice(0, -manifestSuffix.length);
  if (artifactBasePath.endsWith("/latest")) {
    artifactBasePath = `${artifactBasePath.slice(0, -"/latest".length)}/${commit}`;
  }
  const artifactUrl = (target: string): string => {
    const url = new URL(manifestLocation.href);
    url.pathname = `${artifactBasePath}/${target}`;
    return url.href;
  };
  return {
    url: artifactUrl(CMUX_TUI_LINUX_TARGET),
    sha256,
    commit,
    builtAt: typeof record.builtAt === "string" ? record.builtAt : null,
    hookUrl: artifactUrl(CMUX_TUI_HOOK_LINUX_TARGET),
    hookSha256,
    acpmuxUrl: /^[0-9a-f]{64}$/.test(acpmuxSha256) ? artifactUrl(CMUX_TUI_ACPMUX_LINUX_TARGET) : null,
    acpmuxSha256: /^[0-9a-f]{64}$/.test(acpmuxSha256) ? acpmuxSha256 : null,
  };
}

/** The image bake refuses a cmux-tui build without acpmux: every Cloud machine ships it (B9). */
export function requireCmuxTuiAcpmux(source: CmuxTuiSource, manifestUrl: string, provider: ProviderId = "freestyle"): void {
  if (!source.acpmuxUrl || !source.acpmuxSha256) {
    throw new ProviderArtifactUnavailableError(provider, { manifestUrl, target: CMUX_TUI_ACPMUX_LINUX_TARGET });
  }
}

/** The manifest of one published commit, a sibling of the rolling `latest` pointer. */
export function cmuxTuiPinnedManifestUrl(commit: string, provider: ProviderId = "freestyle"): string {
  if (!/^[0-9a-f]{40}$/.test(commit)) {
    throw new ProviderError(provider, `cmux-tui pin commit ${JSON.stringify(commit)} is not a full sha`);
  }
  const url = new URL(cmuxTuiManifestUrl(provider));
  const segments = url.pathname.split("/");
  if (segments.at(-1) !== "manifest.json") {
    throw new ProviderError(provider, `cmux-tui manifest URL ${url.href} does not end in /manifest.json`);
  }
  // `<base>/<pointer>/manifest.json` -> `<base>/<commit>/manifest.json`; a
  // root-level `/manifest.json` gains the commit segment. Origin and query survive.
  if (segments.length >= 3) segments[segments.length - 2] = commit;
  else segments.splice(segments.length - 1, 0, commit);
  url.pathname = segments.join("/");
  return url.href;
}

/** The Rust target every Cloud machine runs. */
export const CMUX_TUI_RELEASE_TARGET = "x86_64-unknown-linux-musl";
/** The signed channel an unpinned bake takes its commit from: `channels/linux-<channel>.json`. */
export const CMUX_TUI_RELEASE_CHANNEL = "feat-cmux-next";

/**
 * The commit CMUX_VM_CMUX_TUI_MANIFEST_URL pins (`files.cmux.com/cmux-tui/<commit>/manifest.json`),
 * or null to follow the signed channel (unset, or the rolling `latest/manifest.json`). Only the
 * commit is taken from the URL: the build itself comes from that commit's signed release file,
 * which names files.cmux.com URLs only, so a pin elsewhere is refused instead of ignored.
 */
export function cmuxTuiPinnedCommit(provider: ProviderId = "freestyle"): string | null {
  const url = cmuxTuiManifestUrl(provider);
  const match = /^([0-9a-f]{40}|latest)\/manifest\.json$/.exec(
    url.startsWith(LINUX_RELEASE_FILES_PREFIX) ? url.slice(LINUX_RELEASE_FILES_PREFIX.length) : "",
  );
  if (!match) {
    throw new ProviderError(
      provider,
      `CMUX_VM_CMUX_TUI_MANIFEST_URL ${url} is not ${LINUX_RELEASE_FILES_PREFIX}<commit>/manifest.json: the bake installs only what that commit's signed release.json names`,
    );
  }
  return match[1] === "latest" ? null : match[1];
}

/** Fetches a file's text, null on a 404; throws on any other failure. */
export type CmuxTuiFetchText = (url: string) => Promise<string | null>;

const fetchCmuxTuiText: CmuxTuiFetchText = async (url) => {
  const response = await fetch(url, { signal: AbortSignal.timeout(20_000), cache: "no-store" });
  if (response.status === 404) return null;
  if (!response.ok) throw new Error(`${url} -> ${response.status}`);
  return response.text();
};

function releaseBinary(release: LinuxRelease, name: string, provider: ProviderId): { url: string; sha256: string; size: number } {
  const file = release.file(CMUX_TUI_RELEASE_TARGET, name);
  if (!file) {
    throw new ProviderArtifactUnavailableError(provider, {
      manifestUrl: `${LINUX_RELEASE_FILES_PREFIX}${release.commit}/release.json`,
      target: `${name}-${CMUX_TUI_RELEASE_TARGET}`,
    });
  }
  return file;
}

/**
 * acpmux of `release`: from the release when it lists it. Phase 1 release files list only
 * cmux-tui and cmux-tui-hook (phase 1b adds acpmux), so until then acpmux alone still takes its
 * sha256 from the same commit's manifest.json; the daemon and its hook never do.
 */
async function releaseAcpmux(
  release: LinuxRelease,
  fetchText: CmuxTuiFetchText,
  provider: ProviderId,
): Promise<{ acpmuxUrl: string | null; acpmuxSha256: string | null; acpmuxSize: number | null }> {
  const signed = release.file(CMUX_TUI_RELEASE_TARGET, "cmux-tui-acpmux");
  if (signed) return { acpmuxUrl: signed.url, acpmuxSha256: signed.sha256, acpmuxSize: signed.size };
  const none = { acpmuxUrl: null, acpmuxSha256: null, acpmuxSize: null };
  if (release.treeKey) return none;
  const manifestUrl = `${LINUX_RELEASE_FILES_PREFIX}${release.commit}/manifest.json`;
  const text = await fetchText(manifestUrl);
  if (text === null) return none;
  let manifest: CmuxTuiSource;
  try {
    manifest = parseCmuxTuiManifest(manifestUrl, JSON.parse(text) as unknown, provider);
  } catch {
    return none;
  }
  if (manifest.commit !== release.commit) return none;
  return { acpmuxUrl: manifest.acpmuxUrl ?? null, acpmuxSha256: manifest.acpmuxSha256 ?? null, acpmuxSize: null };
}

/**
 * The Linux build of `commit` from its signed `<commit>/release.json` (verified with the keys
 * compiled into linuxRelease.ts): the daemon and hook URLs, sha256s and sizes all come from
 * the signed payload. Null when the commit published no release file (only built runs sign).
 */
export async function cmuxTuiSourceOfCommit(
  commit: string,
  options: { readonly provider?: ProviderId; readonly fetchText?: CmuxTuiFetchText; readonly keys?: readonly LinuxReleaseKey[] } = {},
): Promise<CmuxTuiSource | null> {
  const provider = options.provider ?? "freestyle";
  const fetchText = options.fetchText ?? fetchCmuxTuiText;
  const url = `${LINUX_RELEASE_FILES_PREFIX}${commit}/release.json`;
  const body = await fetchText(url);
  if (body === null) return null;
  let release: LinuxRelease;
  try {
    release = verifyLinuxRelease(body, { commit }, options.keys ?? linuxReleaseTrustedKeys());
  } catch (err) {
    throw new ProviderError(provider, `cmux-tui release file ${url} is refused: ${err instanceof Error ? err.message : String(err)}`);
  }
  const daemon = releaseBinary(release, "cmux-tui", provider);
  const hook = releaseBinary(release, "cmux-tui-hook", provider);
  return {
    url: daemon.url,
    sha256: daemon.sha256,
    size: daemon.size,
    commit,
    builtAt: null,
    hookUrl: hook.url,
    hookSha256: hook.sha256,
    hookSize: hook.size,
    ...(await releaseAcpmux(release, fetchText, provider)),
  };
}

/** The commit the signed `channels/linux-<channel>.json` points at. */
async function cmuxTuiChannelCommit(fetchText: CmuxTuiFetchText, keys: readonly LinuxReleaseKey[], provider: ProviderId): Promise<string> {
  const url = `${LINUX_RELEASE_FILES_PREFIX}channels/linux-${CMUX_TUI_RELEASE_CHANNEL}.json`;
  const body = await fetchText(url);
  if (body === null) throw new ProviderError(provider, `cmux-tui channel ${url} is not published`);
  try {
    return verifyLinuxRelease(body, { channel: CMUX_TUI_RELEASE_CHANNEL }, keys).commit;
  } catch (err) {
    throw new ProviderError(provider, `cmux-tui channel ${url} is refused: ${err instanceof Error ? err.message : String(err)}`);
  }
}

let cmuxTuiSourceCache: { pin: string; fetchedAt: number; source: CmuxTuiSource } | null = null;

/**
 * The Linux daemon build to install (cached 5 min per pin): the pinned commit
 * (cmuxTuiPinnedCommit), else the commit the signed channel points at, then that commit's
 * verified release file (cmuxTuiSourceOfCommit). Neither `latest/manifest.json` nor any
 * other unsigned file chooses the daemon or its sha256.
 */
export async function resolveCmuxTuiSource(
  provider: ProviderId = "freestyle",
  options: { readonly fetchText?: CmuxTuiFetchText; readonly keys?: readonly LinuxReleaseKey[] } = {},
): Promise<CmuxTuiSource> {
  const pinned = cmuxTuiPinnedCommit(provider);
  const pin = pinned ?? `channel:${CMUX_TUI_RELEASE_CHANNEL}`;
  if (cmuxTuiSourceCache && cmuxTuiSourceCache.pin === pin && Date.now() - cmuxTuiSourceCache.fetchedAt < CMUX_TUI_MANIFEST_CACHE_MS) {
    return cmuxTuiSourceCache.source;
  }
  const fetchText = options.fetchText ?? fetchCmuxTuiText;
  const keys = options.keys ?? linuxReleaseTrustedKeys();
  let source: CmuxTuiSource | null;
  try {
    const commit = pinned ?? (await cmuxTuiChannelCommit(fetchText, keys, provider));
    source = await cmuxTuiSourceOfCommit(commit, { provider, fetchText, keys });
    if (!source) {
      throw new ProviderError(provider, `cmux-tui ${commit.slice(0, 12)} has no signed release file (${LINUX_RELEASE_FILES_PREFIX}${commit}/release.json); pin a commit whose build run published one`);
    }
  } catch (err) {
    if (cmuxTuiSourceCache?.pin === pin && !(err instanceof ProviderError)) {
      // A transient outage must not break creates: reuse the last verified build.
      return cmuxTuiSourceCache.source;
    }
    throw err instanceof ProviderError ? err : new ProviderError(provider, "cmux-tui release fetch failed", err);
  }
  cmuxTuiSourceCache = { pin, fetchedAt: Date.now(), source };
  return source;
}

/** Test hook. */
export function resetCmuxTuiSourceCache(): void {
  cmuxTuiSourceCache = null;
}

/**
 * Installs the pinned cmux-tui binary onto the machine, skipping the download when
 * the installed copy already matches the pin. The VM fetches the ~50 MB static musl
 * binary itself (in-region, seconds) instead of the driver pushing a base64 payload
 * through the provider API on every cold create.
 *
 * Runs as root and installs into the daemon's own home, so a work-user machine
 * gets a binary its sessions can execute (/root is 0700) and a legacy machine
 * keeps the one it already has.
 *
 * The same command installs the coding-agent hooks, so every baked machine
 * ships them.
 */
export function cmuxTuiInstallCommand(source: CmuxTuiSource): string {
  const bin = '"$CMUX_TUI_BIN"';
  const tmp = '"$CMUX_TUI_TMP"';
  return [
    cmuxTuiLayoutSelector(),
    `CMUX_TUI_TMP="$CMUX_TUI_BIN.tmp"`,
    `mkdir -p "$(dirname "$CMUX_TUI_BIN")"`,
    `if [ -x ${bin} ] && ${pinnedFile(source.sha256, bin, source.size)}; then :; else ${fetchTo(tmp, source.url, source.size)} && ${pinnedFile(source.sha256, tmp, source.size)} && chmod 755 ${tmp} && mv -f ${tmp} ${bin}; fi`,
    `ln -sfn ${bin} /usr/local/bin/cmux-tui`,
    ...hookHelperInstallSteps(source),
    ...acpmuxInstallSteps(source),
    // Only the nodes this install created, never the daemon's state tree.
    `if [ "$CMUX_TUI_USER" != root ]; then chown "$CMUX_TUI_USER:$CMUX_TUI_USER" "$CMUX_TUI_HOME/.cmux" "$CMUX_TUI_HOME/.cmux/bin" ${bin} ${HOOK_BIN}${source.acpmuxSha256 ? ` ${ACPMUX_BIN}` : ""} 2>/dev/null || true; fi`,
    `${bin} --version`,
    ...agentHooksInstallSteps(),
  ].join(" && ");
}

/** Keep the canonical user service's ~/.local/bin/acpmux path valid. */
export function cmuxTuiAcpmuxLinkCommand(binary = '"$CMUX_TUI_BIN"', global = false): string {
  return [
    `mkdir -p "$CMUX_TUI_HOME/.local/bin"`,
    `chown "$CMUX_TUI_USER:$CMUX_TUI_USER" "$CMUX_TUI_HOME/.local" "$CMUX_TUI_HOME/.local/bin"`,
    `ln -sfn ${binary} "$CMUX_TUI_HOME/.local/bin/acpmux"`,
    `chown -h "$CMUX_TUI_USER:$CMUX_TUI_USER" "$CMUX_TUI_HOME/.local/bin/acpmux"`,
    ...(global ? [`ln -sfn ${binary} /usr/local/bin/acpmux`] : []),
  ].join(" && ");
}

/** acpmux.service's own PATH (systemd expands %h); a baked image's drop-in puts its store ahead of it. */
export const ACPMUX_UNIT_PATH = "%h/.local/bin:%h/.bun/bin:%h/.cargo/bin:%h/bin:/usr/local/bin:/usr/bin:/bin";

/** Install and start acpmux's canonical per-user service on a baked Linux image. */
export function cmuxTuiServiceInstallCommand(): string {
  const unit = `[Unit]
Description=acpmux daemon
After=default.target
StartLimitIntervalSec=0

[Service]
Type=simple
Environment=PATH=${ACPMUX_UNIT_PATH}
ExecStart=%h/.local/bin/acpmux daemon run --take-over
WorkingDirectory=%h
Restart=always
RestartPreventExitStatus=75
RestartSec=3
RestartSteps=5
RestartMaxDelaySec=60
KillMode=process
TimeoutStopSec=30
NotifyAccess=main
WatchdogSignal=SIGTERM
CPUWeight=1000
IOWeight=1000
Slice=acpmuxdaemon.slice

[Install]
WantedBy=default.target
`;
  const settleScript = cmuxTuiDaemonSettleScript();
  const settle = `XDG_RUNTIME_DIR="/run/user/$(id -u "$CMUX_TUI_USER")" sh -c ${shellQuote(settleScript)}`;
  return [
    cmuxTuiLayoutSelector(),
    `if [ "$CMUX_TUI_LAYOUT" = user ] && command -v loginctl >/dev/null 2>&1; then loginctl enable-linger "$CMUX_TUI_USER"; fi`,
    `if [ "$CMUX_TUI_LAYOUT" = user ]; then`,
    // Linger enables persistence but does not start a user manager on a fresh
    // image. Start that manager before waiting for its bus, otherwise the
    // first `systemctl --user` call races a manager that has never spawned.
    `systemctl start "user@$(id -u "$CMUX_TUI_USER").service" >/dev/null 2>&1 || true`,
    `i=0; while [ "$i" -lt 30 ] && [ ! -S "/run/user/$(id -u "$CMUX_TUI_USER")/bus" ]; do i=$((i + 1)); sleep 1; done; test -S "/run/user/$(id -u "$CMUX_TUI_USER")/bus"`,
    `mkdir -p "$CMUX_TUI_HOME/.config/systemd/user"`,
    `cat > "$CMUX_TUI_HOME/.config/systemd/user/acpmux.service" <<'ACPMUX_UNIT'`,
    unit.trimEnd(),
    `ACPMUX_UNIT`,
    `chown -R "$CMUX_TUI_USER:$CMUX_TUI_USER" "$CMUX_TUI_HOME/.config"`,
    `XDG_RUNTIME_DIR="/run/user/$(id -u "$CMUX_TUI_USER")" setpriv --reuid="$CMUX_TUI_USER" --regid="$CMUX_TUI_USER" --init-groups env HOME="$CMUX_TUI_HOME" USER="$CMUX_TUI_USER" LOGNAME="$CMUX_TUI_USER" systemctl --user daemon-reload`,
    `${cmuxTuiAsDaemonUser('XDG_RUNTIME_DIR="/run/user/$(id -u "$CMUX_TUI_USER")" systemctl --user stop acpmux.service >/dev/null 2>&1 || true')}`,
    `${cmuxTuiAsDaemonUser('XDG_RUNTIME_DIR="/run/user/$(id -u "$CMUX_TUI_USER")" timeout 15s "$CMUX_TUI_HOME/.local/bin/acpmux" daemon shutdown --keep-agents >/dev/null 2>&1 || true')}`,
    `${cmuxTuiAsDaemonUser(settle)} || { echo "acpmux daemon did not stop before service start" >&2; exit 3; }`,
    `XDG_RUNTIME_DIR="/run/user/$(id -u "$CMUX_TUI_USER")" setpriv --reuid="$CMUX_TUI_USER" --regid="$CMUX_TUI_USER" --init-groups env HOME="$CMUX_TUI_HOME" USER="$CMUX_TUI_USER" LOGNAME="$CMUX_TUI_USER" systemctl --user enable --now acpmux.service && XDG_RUNTIME_DIR="/run/user/$(id -u "$CMUX_TUI_USER")" setpriv --reuid="$CMUX_TUI_USER" --regid="$CMUX_TUI_USER" --init-groups env HOME="$CMUX_TUI_HOME" USER="$CMUX_TUI_USER" LOGNAME="$CMUX_TUI_USER" systemctl --user is-active --quiet acpmux.service`,
    `fi`,
  ].join("\n");
}

/** Wait for a detached daemon to release its lock before the user unit takes over. */
export function cmuxTuiDaemonSettleScript(): string {
  return `stop_lock_holder() { lock="$HOME/.acpmux/daemon.lock"; if command -v flock >/dev/null 2>&1 && flock -n "$lock" true 2>/dev/null; then return 0; fi; lock_pid=$(sed -n '1p' "$lock" 2>/dev/null); case "$lock_pid" in ''|*[!0-9]*) return 0;; esac; kill -0 "$lock_pid" 2>/dev/null || return 0; exe=$(readlink -f "/proc/$lock_pid/exe" 2>/dev/null) || return 3; exe=\${exe%" (deleted)"}; case "$exe" in */acpmux) ;; *) return 3;; esac; cmd=$(tr '\\0' ' ' < "/proc/$lock_pid/cmdline" 2>/dev/null) || return 3; case "$cmd" in *" daemon run"*|*" acp daemon run"*) ;; *) return 3;; esac; kill "$lock_pid" 2>/dev/null || return 3; j=0; while kill -0 "$lock_pid" 2>/dev/null && [ "$j" -lt 15 ]; do sleep 1; j=$((j + 1)); done; if kill -0 "$lock_pid" 2>/dev/null; then kill -KILL "$lock_pid" 2>/dev/null || return 3; fi; j=0; while kill -0 "$lock_pid" 2>/dev/null && [ "$j" -lt 3 ]; do sleep 1; j=$((j + 1)); done; kill -0 "$lock_pid" 2>/dev/null && return 3; return 0; }; probe_status() { status=$(timeout 5s "$HOME/.local/bin/acpmux" --json daemon status 2>&1); status_rc=$?; if [ "$status_rc" -eq 0 ]; then return 0; fi; case "$status" in *"no acpmux daemon at "*|*'"code":"server.unavailable"'*|*"cannot connect to the local server"*) status=; return 0;; *) printf 'acpmux daemon status failed (exit %s): %s\\n' "$status_rc" "$status" >&2; return 3;; esac; }; i=0; while [ "$i" -lt 30 ]; do probe_status || exit 3; pid=$(printf '%s\\n' "$status" | sed -nE 's/.*"pid"[[:space:]]*:[[:space:]]*([0-9]+).*/\\1/p'); if [ -z "$pid" ] || ! kill -0 "$pid" 2>/dev/null; then break; fi; i=$((i + 1)); sleep 1; done; probe_status || exit 3; pid=$(printf '%s\\n' "$status" | sed -nE 's/.*"pid"[[:space:]]*:[[:space:]]*([0-9]+).*/\\1/p'); stop_lock_holder || exit 3; [ -z "$pid" ] || ! kill -0 "$pid" 2>/dev/null`;
}

const HOOK_BIN = '"$CMUX_TUI_HOOK_BIN"';
const HOOK_TMP = '"$CMUX_TUI_HOOK_TMP"';
/** Where `cmux-tui agent hook install` copies the helper for the daemon user (agent_hook_install.rs installed_helper). */
const INSTALLED_HOOK = '"$CMUX_TUI_HOME/.local/share/cmux-tui/bin/cmux-tui-hook"';

/** Exit 0 when `path` has the pinned sha256 and, when the release signed one, the pinned size. */
function pinnedFile(sha256: string, path: string, size?: number | null): string {
  const sized = size ? `[ "$(wc -c < ${path})" -eq ${size} ] && ` : "";
  return `${sized}printf '%s  %s\n' ${shellQuote(sha256)} ${path} | sha256sum -c >/dev/null 2>&1`;
}

/** Downloads `url`; with a signed size, curl refuses a larger response before it fills the disk. */
function fetchTo(path: string, url: string, size?: number | null): string {
  const cap = size ? `--max-filesize ${size} ` : "";
  return (
    `if command -v curl >/dev/null 2>&1; then curl -fsSL --retry 3 ${cap}-o ${path} ${shellQuote(url)}; ` +
    `elif command -v wget >/dev/null 2>&1; then wget -q -O ${path} ${shellQuote(url)}; ` +
    `else false; fi`
  );
}

/**
 * The `cmux-tui-hook` helper lands beside the daemon binary: that is the one
 * place `cmux-tui agent hook install` looks for it without a PATH search
 * (agent_hook_install.rs locate_helper_source). Same pin discipline as the daemon.
 */
function hookHelperInstallSteps(source: CmuxTuiSource): string[] {
  return [
    `CMUX_TUI_HOOK_BIN="$(dirname "$CMUX_TUI_BIN")/cmux-tui-hook"`,
    `CMUX_TUI_HOOK_TMP="$CMUX_TUI_HOOK_BIN.tmp"`,
    `if [ -x ${HOOK_BIN} ] && ${pinnedFile(source.hookSha256, HOOK_BIN, source.hookSize)}; then :; else ${fetchTo(HOOK_TMP, source.hookUrl, source.hookSize)} && ${pinnedFile(source.hookSha256, HOOK_TMP, source.hookSize)} && chmod 755 ${HOOK_TMP} && mv -f ${HOOK_TMP} ${HOOK_BIN}; fi`,
  ];
}

const ACPMUX_BIN = '"$CMUX_TUI_ACPMUX_BIN"';
const ACPMUX_TMP = '"$CMUX_TUI_ACPMUX_TMP"';
/**
 * acpmux (cloud-subagents-DESIGN.md B9) beside the daemon, from the same manifest commit, with
 * the same pin discipline, and on everyone's PATH through /usr/local/bin (a login shell does not
 * always have the work user's own bin directories). None for a manifest without it.
 */
function acpmuxInstallSteps(source: CmuxTuiSource): string[] {
  if (!source.acpmuxUrl || !source.acpmuxSha256) return [cmuxTuiAcpmuxLinkCommand()];
  return [
    `CMUX_TUI_ACPMUX_BIN="$(dirname "$CMUX_TUI_BIN")/acpmux"`,
    `CMUX_TUI_ACPMUX_TMP="$CMUX_TUI_ACPMUX_BIN.tmp"`,
    `if [ -x ${ACPMUX_BIN} ] && ${pinnedFile(source.acpmuxSha256, ACPMUX_BIN, source.acpmuxSize)}; then :; else ${fetchTo(ACPMUX_TMP, source.acpmuxUrl, source.acpmuxSize)} && ${pinnedFile(source.acpmuxSha256, ACPMUX_TMP, source.acpmuxSize)} && chmod 755 ${ACPMUX_TMP} && mv -f ${ACPMUX_TMP} ${ACPMUX_BIN}; fi`,
    cmuxTuiAcpmuxLinkCommand(ACPMUX_BIN, true),
    `${ACPMUX_BIN} --version`,
  ];
}

/**
 * Writes the Claude Code and Codex hook entries for the daemon user and copies
 * the helper into that user's data dir, then proves it: the installed helper
 * is byte-equal to the pinned one and every provider config carries the
 * cmux marker. Idempotent (the installer rewrites nothing that already matches).
 * The daemon exports CMUX_TUI_HOOK into every pane it spawns, so no restart is
 * needed for an already running daemon; agents pick the hooks up at their
 * next launch.
 */
function agentHooksInstallSteps(): string[] {
  return [
    cmuxTuiAsDaemonUser(`"$CMUX_TUI_BIN" agent hook install ${CMUX_TUI_HOOK_PROVIDERS.join(" ")} >/dev/null`),
    cmuxTuiHooksReadyCheck(),
  ];
}

/**
 * Readiness comes from the installer's own structured status, so a hook entry
 * a user edited or reordered (reported `partial`) is repaired instead of
 * passing a text grep; plus the helper beside the daemon must be byte-equal
 * to the one the daemon user runs.
 */
function cmuxTuiHooksReadyCheck(): string {
  const providers = CMUX_TUI_HOOK_PROVIDERS.join(" ");
  const installed = JSON.stringify([...CMUX_TUI_HOOK_PROVIDERS]);
  return [
    `test -x ${INSTALLED_HOOK}`,
    `cmp -s ${HOOK_BIN} ${INSTALLED_HOOK}`,
    cmuxTuiAsDaemonUser(`"$CMUX_TUI_BIN" --json agent hook status ${providers}`) +
      ` | python3 -c 'import json, sys; r = json.load(sys.stdin); s = {p["provider"]: p["state"] for p in r.get("providers", [])}; sys.exit(0 if all(s.get(i) == "installed" for i in ${installed}) else 1)'`,
  ].join(" && ");
}

/** Exit 0 when the daemon user's coding-agent hooks are installed and current. */
export function cmuxTuiHooksReadyCommand(): string {
  return `${cmuxTuiLayoutSelector()} && CMUX_TUI_HOOK_BIN="$(dirname "$CMUX_TUI_BIN")/cmux-tui-hook" && ${cmuxTuiHooksReadyCheck()}`;
}

/** True when the installed binary matches the pin, sha256 and (when signed) size (exit 0 from this command). */
export function cmuxTuiPinCheckCommand(source: CmuxTuiSource): string {
  return (
    `${cmuxTuiLayoutSelector()} && ` +
    `test -x "$CMUX_TUI_BIN" && ${pinnedFile(source.sha256, '"$CMUX_TUI_BIN"', source.size)}`
  );
}

/**
 * Terminal identity every daemon-spawned pane inherits, the same one the Mac
 * app gives local shells: TERM=xterm-256color and TERM_PROGRAM=cmux. The
 * daemon itself adds COLORTERM=truecolor and cmux's TERM_PROGRAM_VERSION at
 * spawn (cmux_pty::TERMINAL_IDENTITY), so no Ghostty version goes out here.
 * The claude and codex wrappers start those agents with TERM_PROGRAM=ghostty,
 * the name they gate synchronized output, progress reporting, strikethrough
 * and Cmd-click on. cmux-devbox-boot repeats this string byte for byte.
 */
export const CMUX_TUI_DAEMON_TERMINAL_ENV =
  'TERM=xterm-256color TERM_PROGRAM=cmux';

/** The listener bind every container provider uses; cmux-devbox-boot's CMUX_TUI_REMOTE_WS_BIND default. */
export const CMUX_TUI_DEFAULT_REMOTE_WS_BIND = `0.0.0.0:${CMUX_TUI_PORT}`;

/**
 * The daemon command every supervisor runs: cmux-tui as the machine's daemon
 * user, cwd and HOME its home, so every terminal pane it opens is a shell of
 * that user in that home. `remoteWsBind` defaults to the IPv4 wildcard;
 * Freestyle machines are reached at a private VPC address and pass a
 * dual-stack `[::]` bind instead.
 *
 * The layout is chosen on the machine (cmuxTuiLayoutSelector), so a work-user
 * image serves non-root sessions and a machine from a pre-work-user image
 * keeps its root daemon and its /root state until it is recreated. The choice
 * is written to CMUX_TUI_LAYOUT_MARKER_PATH so a machine can be asked which
 * one it took.
 */
export function cmuxTuiDaemonCommand(
  remoteWsBind: string = CMUX_TUI_DEFAULT_REMOTE_WS_BIND,
): string {
  const carrier = cloudClientGrantRequired() ? "" : ` ${CMUX_TUI_TRUSTED_CARRIER_FLAG}`;
  const args = `server start --session ${CMUX_TUI_SESSION} --remote-ws ${remoteWsBind} --remote-ws-insecure-bind${carrier}`;
  return (
    `${cmuxTuiLayoutSelector()}; ` +
    `{ mkdir -p /etc/cmux 2>/dev/null; printf '%s\\n' "$CMUX_TUI_LAYOUT" > ${CMUX_TUI_LAYOUT_MARKER_PATH}; } 2>/dev/null; ` +
    `cd "$CMUX_TUI_HOME" && ` +
    cmuxTuiAsDaemonUser(`"$CMUX_TUI_BIN" ${args}`, { exec: true })
  );
}

export function parseJsonObject(text: string): Record<string, unknown> {
  try {
    const value = JSON.parse(text.trim());
    return value && typeof value === "object" && !Array.isArray(value) ? value as Record<string, unknown> : {};
  } catch {
    return {};
  }
}

export function parseJsonArray(text: string): Array<Record<string, unknown>> {
  try {
    const value = JSON.parse(text.trim());
    return Array.isArray(value)
      ? value.filter((entry): entry is Record<string, unknown> => !!entry && typeof entry === "object")
      : [];
  } catch {
    return [];
  }
}

/**
 * Runs `cmux-tui <args>` inside the VM as the daemon's own user and HOME (the
 * daemon's state home). Each provider supplies its own transport: Freestyle's
 * VM exec API.
 */
export type CmuxTuiInvoke = (args: string, timeoutMs?: number) => Promise<ExecResult>;
export type CmuxTuiCommandRunner = {
  readonly runCommand: (command: string, timeoutMs?: number) => Promise<ExecResult>;
};

export async function waitForCmuxTuiReady(
  invoke: CmuxTuiInvoke,
  provider: ProviderId,
  vmId: string,
): Promise<void> {
  let last = "";
  for (let attempt = 0; attempt < 15; attempt += 1) {
    const status = await invoke(`server status --session ${CMUX_TUI_SESSION}`).catch(() => null);
    if (status?.exitCode === 0) return;
    last = status ? (status.stderr || status.stdout) : "status probe failed";
    await new Promise((resolve) => setTimeout(resolve, 1000));
  }
  throw new ProviderError(provider, `cmux-tui daemon in ${vmId} did not become ready: ${last}`);
}

/** The installed daemon's build identity and remote protocol, so clients can name a mismatch instead of hanging. */
export async function cmuxTuiDaemonBuild(
  invoke: CmuxTuiInvoke,
): Promise<CmuxRemoteEndpoint["daemonBuild"] | null> {
  const probe = await invoke("remote-probe --json").catch(() => null);
  if (!probe || probe.exitCode !== 0) return null;
  const record = parseJsonObject(probe.stdout);
  const commit = typeof record.build_identity === "string" ? record.build_identity : null;
  const remoteProtocol = typeof record.remote_protocol === "number" ? record.remote_protocol : null;
  const version = typeof record.version === "string" ? record.version : null;
  if (!commit && remoteProtocol === null) return null;
  return { commit, remoteProtocol, version };
}

/** Compatibility invitation mint for older provider callers during trusted-listener rollout. */
export async function mintCmuxTuiInvitation(
  invoke: CmuxTuiInvoke,
  provider: ProviderId,
  vmId: string,
): Promise<NonNullable<CmuxRemoteEndpoint["invitation"]>> {
  const created = await invoke(
    `remote enroll create --session ${CMUX_TUI_SESSION} --ttl 300 --json`,
  );
  if (created.exitCode !== 0) {
    throw new ProviderError(
      provider,
      `cmux-tui enrollment invitation in ${vmId} failed (exit ${created.exitCode})`,
    );
  }
  const uri = parseJsonObject(created.stdout).uri;
  if (typeof uri !== "string" || !uri) {
    throw new ProviderError(provider, `cmux-tui enrollment invitation in ${vmId} returned no uri`);
  }
  let parsed: URL;
  try { parsed = new URL(uri); } catch {
    throw new ProviderError(provider, `cmux-tui enrollment invitation in ${vmId} returned an invalid uri`);
  }
  if (parsed.protocol !== "cmux:" || parsed.hostname !== "enroll") {
    throw new ProviderError(provider, `cmux-tui enrollment invitation in ${vmId} has the wrong scheme`);
  }
  let invitation: Record<string, unknown>;
  try {
    invitation = parseJsonObject(Buffer.from(parsed.pathname.slice(1), "base64url").toString("utf8"));
  } catch {
    throw new ProviderError(provider, `cmux-tui enrollment invitation in ${vmId} has an invalid payload`);
  }
  const invitationId = invitation.id;
  const expiresAtUnix = invitation.expires_at_unix;
  if (typeof invitationId !== "string" || !/^[A-Za-z0-9._:=+/-]{1,128}$/.test(invitationId)) {
    throw new ProviderError(provider, `cmux-tui enrollment invitation in ${vmId} returned no valid id`);
  }
  if (typeof expiresAtUnix !== "number" || !Number.isSafeInteger(expiresAtUnix) || expiresAtUnix <= 0) {
    throw new ProviderError(provider, `cmux-tui enrollment invitation in ${vmId} returned no expiration`);
  }
  return { uri, invitationId, expiresAtUnix };
}

/** One guest command that waits for the exact invitation claim before approval. */
export function cmuxTuiApprovalCommand(invitationId: string, binary?: string): string {
  if (!/^[A-Za-z0-9._:=+/-]{1,128}$/.test(invitationId)) {
    throw new ProviderError("freestyle", "invitation id has an unexpected shape");
  }
  const bin = binary ? shellQuote(binary) : '"$CMUX_TUI_BIN"';
  const run = (args: string) => cmuxTuiAsDaemonUser(`${bin} ${args}`);
  const pending = run(`remote enroll pending --session ${CMUX_TUI_SESSION} --json`);
  const approve = run(
    `remote enroll approve ${shellQuote(invitationId)} --session ${CMUX_TUI_SESSION} --json`,
  );
  const exactPending =
    `python3 -c 'import json,sys; wanted=sys.argv[1]; rows=json.load(sys.stdin); ` +
    `sys.exit(0 if any(isinstance(r,dict) and r.get("invitation_id")==wanted for r in rows) else 1)' ${shellQuote(invitationId)}`;
  return (
    `${cmuxTuiLayoutSelector()} && ` +
    `for cmux_approval_attempt in $(seq 1 120); do ` +
    `if { ${pending}; } | ${exactPending}; then ${approve}; exit $?; fi; ` +
    `sleep 0.25; done; ` +
    `echo 'enrollment claim did not become pending' >&2; exit 75`
  );
}

/** Approval bridge for a client claiming a short-lived Cloud invitation. */
export async function approveCmuxTuiEnrollment(
  runner: CmuxTuiCommandRunner,
  provider: ProviderId,
  vmId: string,
  invitationId: string,
): Promise<{ approved: boolean; state: "approved" | "pending"; deviceFingerprint?: string }> {
  const result = await runner.runCommand(
    cmuxTuiApprovalCommand(invitationId),
    40_000,
  );
  if (result.exitCode !== 0) {
    throw new ProviderError(
      provider,
      `cmux-tui enrollment approval in ${vmId} failed (exit ${result.exitCode})`,
    );
  }
  const fingerprint = parseJsonObject(result.stdout).fingerprint;
  return {
    approved: true,
    state: "approved",
    ...(typeof fingerprint === "string" && fingerprint ? { deviceFingerprint: fingerprint } : {}),
  };
}

/**
 * Everything attach needs from the daemon in ONE guest exec: an optional
 * readiness gate (exit 3 when it fails, so the caller can run the heal), the
 * daemon build (`remote-probe`), the enrolled devices (so a machine where the
 * caller is already enrolled is never restarted under it), and whether the
 * running daemon serves the trusted-carrier listener. Each section is fenced
 * by a marker line so the outputs parse independently.
 */
export const CMUX_TUI_ATTACH_BUNDLE_NOT_READY_EXIT = 3;
const BUNDLE_MARKERS = { probe: "__CMUX_PROBE__", devices: "__CMUX_DEVICES__", trusted: "__CMUX_TRUSTED__", end: "__CMUX_END__" } as const;

/**
 * Prints `1` when the daemon process that owns the cloud session serves the
 * trusted-carrier listener: it was started with the flag or the env, AND the
 * binary it runs parses the flag (`--remote-ws-trusted-carrier --version`
 * exits 0; an older binary rejects the unknown argument with exit 2 before
 * it reaches `--version`). An older binary ignores the env, so the env alone
 * proves nothing; asking the running binary itself also keeps the answer
 * honest while the pinned manifest and the machine's install disagree.
 * Anything else prints `0`.
 */
export function cmuxTuiDaemonPidSelector(): string {
  // NOT `pgrep ... | head -n1`: when the daemon runs as the work user its
  // launcher is `runuser -u cmux -- … cmux-tui server start …`, whose cmdline
  // matches the same pattern and whose pid is LOWER. Picking that wrapper made
  // the trusted-listener probe exec `runuser --remote-ws-trusted-carrier
  // --version`, which fails, so attach refused a perfectly healthy machine.
  // Select the process that IS the binary; comm is `cmux-tui` on both layouts.
  return (
    "p=''; for cmux_tui_pid in $(pgrep -f 'cmux-tui server [s]tart' 2>/dev/null); do " +
    `if [ "$(cat /proc/$cmux_tui_pid/comm 2>/dev/null)" = cmux-tui ]; then p=$cmux_tui_pid; break; fi; done`
  );
}

export function cmuxTuiTrustedListenerProbe(): string {
  return (
    `${cmuxTuiDaemonPidSelector()}; ` +
    `if [ -n "$p" ] && { tr '\\0' '\\n' < "/proc/$p/environ" 2>/dev/null | grep -qx ${shellQuote(`${CMUX_TUI_TRUSTED_CARRIER_ENV}=1`)} || tr '\\0' '\\n' < "/proc/$p/cmdline" 2>/dev/null | grep -qx -- ${shellQuote(CMUX_TUI_TRUSTED_CARRIER_FLAG)}; }` +
    ` && "/proc/$p/exe" ${CMUX_TUI_TRUSTED_CARRIER_FLAG} --version >/dev/null 2>&1; then echo 1; else echo 0; fi`
  );
}

export function cmuxTuiAttachBundleCommand(options: {
  readonly readyGate?: string;
  readonly deviceFingerprint?: string;
  readonly binary?: string;
}): string {
  // The enrolled-device list lives in the DAEMON's state dir, so every call
  // here has to be the daemon's user and HOME. Reading it as root on a
  // work-user machine would find an empty state dir and report a healthy
  // machine as un-enrolled.
  const bin = options.binary ? shellQuote(options.binary) : '"$CMUX_TUI_BIN"';
  // The arguments go INSIDE the drop-to-user block: it is an `if … fi`
  // compound statement, so anything appended after it is a separate command.
  const run = (args: string) => cmuxTuiAsDaemonUser(`${bin} ${args}`);
  const fingerprint = options.deviceFingerprint?.trim();
  if (fingerprint !== undefined && fingerprint !== "" && !/^[A-Za-z0-9._:=+/-]+$/.test(fingerprint)) {
    throw new Error("device fingerprint has an unexpected shape");
  }
  return [
    // Run the readiness probe in a subshell. The Freestyle gate uses `exit` for
    // its success and failure branches; without a subshell those exits terminate
    // the entire attach bundle before the probe, device, and invitation sections.
    ...(options.readyGate ? [`( ${options.readyGate}; ) || exit ${CMUX_TUI_ATTACH_BUNDLE_NOT_READY_EXIT}`] : []),
    cmuxTuiLayoutSelector(),
    `echo ${BUNDLE_MARKERS.probe}`,
    `${run("remote-probe --json")}; echo`,
    `echo ${BUNDLE_MARKERS.devices}`,
    `${run(`remote enroll devices --session ${CMUX_TUI_SESSION} --json`)}; echo`,
    `echo ${BUNDLE_MARKERS.trusted}`,
    cmuxTuiTrustedListenerProbe(),
    `echo ${BUNDLE_MARKERS.end}`,
  ].join("; ");
}

export type CmuxTuiAttachBundle = {
  readonly daemonBuild: CmuxRemoteEndpoint["daemonBuild"] | null;
  /** The caller's device is on the daemon's enrolled list (only known when a fingerprint was given). */
  readonly enrolled: boolean;
  /** The running daemon grants carrier authentication on its cloud listener. */
  readonly trustedCarrier: boolean;
  /** Legacy invitation field; trusted listeners leave it null. */
  readonly invitation: NonNullable<CmuxRemoteEndpoint["invitation"]> | null;
};

/** Parses the fenced stdout of {@link cmuxTuiAttachBundleCommand}. */
export function parseCmuxTuiAttachBundle(
  stdout: string,
  provider: ProviderId,
  vmId: string,
  deviceFingerprint?: string,
): CmuxTuiAttachBundle {
  const section = (from: string, to: string): string => {
    const start = stdout.indexOf(from);
    const end = stdout.indexOf(to);
    if (start === -1 || end === -1 || end < start) return "";
    return stdout.slice(start + from.length, end).trim();
  };
  const probeText = section(BUNDLE_MARKERS.probe, BUNDLE_MARKERS.devices);
  const devicesText = section(BUNDLE_MARKERS.devices, BUNDLE_MARKERS.trusted);
  const trustedText = section(BUNDLE_MARKERS.trusted, BUNDLE_MARKERS.end);
  let daemonBuild: CmuxTuiAttachBundle["daemonBuild"] = null;
  try {
    const record = parseJsonObject(probeText);
    const commit = typeof record.build_identity === "string" ? record.build_identity : null;
    const remoteProtocol = typeof record.remote_protocol === "number" ? record.remote_protocol : null;
    const version = typeof record.version === "string" ? record.version : null;
    if (commit || remoteProtocol !== null) daemonBuild = { commit, remoteProtocol, version };
  } catch {
    daemonBuild = null;
  }
  let enrolled = false;
  if (deviceFingerprint) {
    try {
      enrolled = parseJsonArray(devicesText).some((device) =>
        device.fingerprint === deviceFingerprint && (device.revoked_at_unix === null || device.revoked_at_unix === undefined)
      );
    } catch {
      enrolled = false;
    }
  }
  // Fail closed: a missing or malformed section means the caller must heal.
  const trustedCarrier = trustedText.split("\n").pop()?.trim() === "1";
  void provider;
  void vmId;
  return { daemonBuild, enrolled, trustedCarrier, invitation: null };
}
