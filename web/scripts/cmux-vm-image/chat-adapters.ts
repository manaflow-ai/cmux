/**
 * The chat adapters baked into the image: the program that runs Claude or Codex for a Cloud chat (its ACP adapter;
 * Claude's brings its own Claude Code, 414 MB on disk).
 *
 * A Cloud v2 machine is a machine of this image, and its control plane puts the adapters in
 * `~/.cmux/cloud-v2/npm-<agent>` with `bun add` once the machine is up. The first message waits for that download:
 * over 31 probe starts (2026-12-23 to 12-25) the agent took 0.8 to 2.9 s to start where the download had had time to
 * end (8 starts) and 4.6 to 28.7 s, p50 7.8 s, where it had not (23). A download begun in a restored machine's first
 * seconds also stalls, is stopped at 15 s and begun again.
 *
 * The machine's launcher skips the download when `npm-<agent>/.ok` holds the exact `<package>@<version>` it wants. So
 * the bake leaves that mark, and `node_modules` as a link into a root-owned tree that page-in.ts reads after a clone.
 * A machine that wants another version finds a mark that does not match, removes the link (never the tree) and
 * downloads as before: an old image costs time, never a chat.
 *
 * The versions are cloud-ts's own pins (cloud-ts/server/image/inputs.lock.json), the file the control plane takes its
 * versions from. No package code runs in the bake: --ignore-scripts, as on the machine.
 */
import { DEVBOX_WORK_HOME, DEVBOX_WORK_USER } from "../../services/vms/workUser";
import cloudTsInputs from "../../../cloud-ts/server/image/inputs.lock.json";
import { sq } from "./lock";

/** The pins' file: an input of the cached layers (layers.ts BASE_INPUT_PATHS). */
export const CHAT_ADAPTER_PINS_PATH = "cloud-ts/server/image/inputs.lock.json";
/** Root-owned: the adapters themselves, one folder per agent. */
export const CHAT_ADAPTERS_DIR = "/opt/cmux/chat-adapters";
/** Where the machine's launcher looks (cmux-platform workers/cmux-cloud-v2 agent.ts AGENT_DIR). */
export const CHAT_ADAPTERS_HOME = `${DEVBOX_WORK_HOME}/.cmux/cloud-v2`;
/** Both adapters are 655 MB unpacked (2026-12-25). Over this, something else came along (the musl build is 399 MB). */
export const CHAT_ADAPTERS_CAP_MB = 900;
/** Downloads of one adapter before the bake fails. */
export const CHAT_ADAPTER_ATTEMPTS = 3;

export type ChatAdapter = { readonly agent: "claude" | "codex"; readonly pkg: string; readonly bin: string };

const PACKAGE = /^@[a-z0-9-]+\/[a-z0-9-]+$/;
const VERSION = /^\d+\.\d+\.\d+$/;

/** The adapters of `pins` (package -> exact version), Claude first: the agent a chat starts by default. */
export function chatAdapters(pins: Readonly<Record<string, string>> = cloudTsInputs.adapters): ChatAdapter[] {
  return Object.entries(pins)
    .map(([name, version]): ChatAdapter => {
      if (!PACKAGE.test(name) || !VERSION.test(version)) throw new Error(`chat adapter ${name}@${version} is not an exact pin`);
      return { agent: name.includes("codex") ? "codex" : "claude", pkg: `${name}@${version}`, bin: name.split("/")[1] };
    })
    .sort((a, b) => a.agent.localeCompare(b.agent));
}

/** Download one adapter into its root-owned folder, from nothing each time. */
export function chatAdapterInstallCommand(adapter: ChatAdapter, root = CHAT_ADAPTERS_DIR): string {
  const dir = `${root}/${adapter.agent}`;
  return [
    `rm -rf ${sq(dir)} && mkdir -p ${sq(dir)} && cd ${sq(dir)}`,
    `printf '%s' '{"private":true}' > package.json`,
    `timeout -k 5 120 bun add --ignore-scripts --exact --no-progress --no-summary ${sq(adapter.pkg)}`,
    `test -x ${sq(`${dir}/node_modules/.bin/${adapter.bin}`)}`,
    `chmod -R go+rX,go-w ${sq(dir)}`,
  ].join(" && ");
}

/**
 * Give the work user what its launcher looks for: per agent a folder of its own holding the link and, last, the mark.
 * Prints `chat-adapters-mb N` and fails over the cap.
 */
export function chatAdaptersLinkCommand(
  adapters: readonly ChatAdapter[] = chatAdapters(),
  { root = CHAT_ADAPTERS_DIR, home = CHAT_ADAPTERS_HOME, owner = DEVBOX_WORK_USER }: { root?: string; home?: string; owner?: string } = {},
): string {
  const install = (mode: string, dirs: string[]) => `install -d -o ${sq(owner)} -g "$(id -gn ${sq(owner)})" -m ${mode} ${dirs.map(sq).join(" ")}`;
  return [
    "set -eu",
    install("0700", [home]),
    ...adapters.flatMap((a) => {
      const at = `${home}/npm-${a.agent}`;
      return [
        install("0755", [at]),
        `rm -f ${sq(`${at}/.ok`)}`,
        `ln -sfn ${sq(`${root}/${a.agent}/node_modules`)} ${sq(`${at}/node_modules`)}`,
        `test -x ${sq(`${at}/node_modules/.bin/${a.bin}`)}`,
        `printf %s ${sq(a.pkg)} > ${sq(`${at}/.ok`)}`,
        `chown -h "${owner}:$(id -gn ${sq(owner)})" ${sq(`${at}/node_modules`)} ${sq(`${at}/.ok`)}`,
      ];
    }),
    `mb=$(du -sm ${sq(root)} | cut -f1)`,
    'echo "chat-adapters-mb $mb"',
    `if [ "$mb" -gt ${CHAT_ADAPTERS_CAP_MB} ]; then echo "the chat adapters are $mb MB, over the ${CHAT_ADAPTERS_CAP_MB} MB cap" >&2; exit 1; fi`,
  ].join("\n");
}
