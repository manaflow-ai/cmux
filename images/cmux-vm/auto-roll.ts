#!/usr/bin/env bun
// The Cloud VM image roll (.github/workflows/cloud-vm-image-roll.yml): a feat-cmux-next cmux-tui build or
// image change is pinned, baked and gated with no hand PR, then made production's first boot image by a bot
// commit, and taken back out by one when the production smoke after that commit's deploy is red.
//
//   bun images/cmux-vm/auto-roll.ts plan --event dispatch|build|push|newest [--commit <40-hex>] [--before <sha>]
//       [--dry-run auto|true|false] [--tip <ref>] [--repo <checkout>] [--channel <url|file>]
//     A push roll pins the commit the Cloud machine channel serves (RFD 0224 phase 4: the image carries the binary
//     running VMs take), else the newest published build when the channel is unreadable or its commit fails a guard.
//     A newest roll (the cadence tick) picks its build the same way, then plans it as a build roll.
//     Prints what to roll as JSON: roll (true|false), reason, pin (the cmux-tui commit to pin, or ""),
//     dryRun, and the fix commits (sha, merged-at, subject) the roll carries. Reads git and files.cmux.com only.
//     Fails closed (exits non-zero) on a shallow checkout or a pinned commit the checkout lacks: the guard that
//     never rolls an older build needs the pin's history.
//   bun images/cmux-vm/auto-roll.ts approve --candidate <channel-dev.json> --revision <ci-RUN-ATTEMPT>
//       --run <roll run id> --attempt <roll run attempt> [--wrangler <path>] [--lock <path>] [--platform-wrangler <path>]
//     Puts the baked, gated image first in production's VM_BOOT_IMAGES and last in staging's, trims the
//     oldest auto-rolled entries, and refuses when the lock no longer hashes to what was baked. --platform-wrangler
//     (cmux-platform's root wrangler.jsonc) names its CLOUD_VM_API_IMAGE pins, which are never trimmed.
//   bun images/cmux-vm/auto-roll.ts behind --pin <40-hex> [--lock <path>] [--repo <checkout>]
//     Exits 3 when the pin is older than the cmux-tui the lock pins (a newer roll landed while this one baked),
//     0 when it may roll; fails closed on a shallow checkout or a commit it lacks. image-roll-push.sh asks before
//     it writes the pin onto the tip.
//     --rollout-pct N (0-100; cloud-vm-image-roll.yml passes vars.CLOUD_VM_IMAGE_FIRST_PCT, unset = absent) stages the
//     new first entry for N% of teams (RFD 0224 phase 4), when the Worker beside --wrangler takes rolloutPct.
//   bun images/cmux-vm/auto-roll.ts widen [--hold <reason>] [--dry-run] [--wrangler <path>]
//     Steps production's first entry's rolloutPct to the next of 1/10/50/100 (the field is dropped at 100); a
//     --hold reason, or a first entry with no rolloutPct, changes nothing. Prints JSON: widened, image, from, to, reason.
//   bun images/cmux-vm/auto-roll.ts rollback --image <id> [--wrangler <path>] [--platform-wrangler <path>] [--records-ref <ref>]
//     (refuses an image cmux-platform pins)
//     Removes an auto-rolled image from both lists wherever it is, so it can never be first again. When it was
//     first, the newest proven image boots (provenFirst below; --records-ref: the fetched cloud-image-rolls branch);
//     an unproven one only when none is left, with a warning. Prints what it did; never removes a hand-approved image.
//   bun images/cmux-vm/auto-roll.ts next --image <id> [--wrangler <path>] [--platform-wrangler <path>] [--records-ref <ref>]
//     The image a rollback put first failed too: moves it behind every other one, so the next proven image boots.
//   bun images/cmux-vm/auto-roll.ts settle --kind roll|rollback --image <id> --deploy <result> --product <outcome> [--smoke-ran <gate output>] [--worker-deploy <step outcome>]
//       --boot-image <id> --deployed-wrangler <path> [--wrangler <tip path>] [--attempt <n>]
//     What cmux-vm.yml's image-roll-settle does after a roll or rollback commit's production deploy and smoke
//     (see settle() below). Prints the decision as JSON; changes nothing.
//   bun images/cmux-vm/auto-roll.ts check [--max-behind <n>] [--wrangler <path>]
//     The detector for a stale boot image: exits 1 when an environment's boot entry (production's first, staging's
//     last: BOOT_ENTRY) trails production's newest roll by more than n rolls (default MAX_ROLLS_BEHIND).
//   bun images/cmux-vm/auto-roll.ts skew [--channel <file>] [--lock <path>] [--max-behind <commits>] [--repo <checkout>]
//     RFD 0224 phase 4 (images from the binary's SHA): how far the image lock's cmux-tui pin trails the commit the
//     Cloud machine channel (files.cmux.com/cmux-tui/channels/cloud-machine.json, or --channel) serves running VMs.
//     Prints JSON; exits 1 when the pin is not the channel's commit and trails it by more than n first-parent
//     commits (default MAX_BINARY_SKEW). Reads the envelope's payload only: a detector, not an install, so the
//     signature check stays with the in-VM updater.
//
// Every edit rewrites only the two VM_BOOT_IMAGES string values; the rest of wrangler.jsonc keeps its bytes.
import { spawn, spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { readFileSync, writeFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
export const DEFAULT_WRANGLER = path.join(ROOT, "workers/cmux-vm/wrangler.jsonc");
export const DEFAULT_LOCK = path.join(ROOT, "images/cmux-vm/inputs.lock.json");
export const MODE_FILE = path.join(ROOT, "images/cmux-vm/auto-roll.json");

/** Ids this tool writes; only these are ever trimmed or rolled back. */
export const AUTO_PREFIX = "cloud-native-auto-";
/** Auto-rolled entries each list keeps (the newest); older ones leave the list, never a hand-approved one. */
export const KEEP_AUTO = 6;
/** The Worker refuses a longer list and then disables every approved image (src/upstream/live-images.ts). */
export const MAX_ENTRIES = 32;
/** Cloudflare refuses a Worker text binding over 5.1 kB (code 10054), so the whole deploy fails (cmux-vm runs
 * 42361417513 and 42361837374: staging's 26 entries were 6.0 kB). Bytes of the binding's value, the list's JSON. */
export const MAX_BYTES = 5_120;
export const SERVICES = {
  production: ["cloud-platform-production", "ci-product-smoke", "ci-product-smoke-platform"],
  staging: ["cloud-platform-dev", "cloud-platform-staging"],
} as const;
/** The paths whose change is a change to what the image carries (the push trigger's paths). */
export const IMAGE_PATHS = ["images/cmux-vm", "web/scripts/cmux-vm-image", ":(exclude)images/cmux-vm/channels"];

export type BootImage = {
  id: string;
  revision: string;
  displayName: string;
  snapshotId: string;
  services: string[];
  /** The image's inputs key (bake.ts bakeInputsSha256): absent on entries from before it and on bakes it does not cover. */
  inputs_sha256?: string;
  /**
   * The same bake at another size (bake.ts --large): its own snapshot and the size a VM made from it boots at. The
   * Worker boots it for a create that asks for exactly this size, so no resize follows; any other create boots
   * `snapshotId` and grows.
   */
  large?: LargeVariant;
  /**
   * RFD 0224 phase 4 (staged %): on production's first entry, the share of teams (0-99) the Worker boots it for by
   * default (src/upstream/live-images.ts stagedOrder); every other team boots the entry after it. Absent: every team.
   * approve --rollout-pct writes it, widen steps it along ROLLOUT_STEPS and drops it at 100.
   */
  rolloutPct?: number;
};
export type LargeVariant = { snapshotId: string; vcpus: number; memoryMib: number; diskMib: number };
type Env = keyof typeof SERVICES;
/**
 * The environments whose entry lists a roll's large image: staging only (the cmux-vm development and staging share),
 * until booting it there has been watched. Production's entry never carries one, so production creates are unchanged.
 */
export const LARGE_ENVS: ReadonlyArray<Env> = ["staging"];

// ---- wrangler.jsonc: the VM_BOOT_IMAGES value of one environment ----

const ENV_KEYS: Record<Env, string> = { staging: '"staging": {', production: '"production": {' };

/** The span of `"VM_BOOT_IMAGES": "<json string>"` inside env.<name>, with the decoded list. */
export function locate(text: string, env: Env): { start: number; end: number; images: BootImage[] } {
  const envAt = text.indexOf(ENV_KEYS[env]);
  if (envAt < 0) throw new Error(`wrangler.jsonc has no env ${env}`);
  // The next environment key bounds the search, so staging never reads production's value.
  const nextEnv = env === "staging" ? text.indexOf(ENV_KEYS.production, envAt) : -1;
  const re = /"VM_BOOT_IMAGES": ("(?:[^"\\\n]|\\.)*")/gu;
  re.lastIndex = envAt;
  const match = re.exec(text);
  if (!match || (nextEnv >= 0 && match.index > nextEnv)) throw new Error(`env ${env} has no VM_BOOT_IMAGES`);
  const literal = match[1]!;
  const start = match.index + match[0].length - literal.length;
  const images = JSON.parse(JSON.parse(literal) as string) as BootImage[];
  validate(images, env);
  return { start, end: start + literal.length, images };
}

export function replaceList(text: string, env: Env, images: BootImage[]): string {
  validate(images, env);
  // Only a write is held to the size cap: settle still reads a deployed commit's list from before a trim.
  const bytes = Buffer.byteLength(JSON.stringify(images), "utf8");
  if (bytes > MAX_BYTES) throw new Error(`env ${env} VM_BOOT_IMAGES: ${bytes} bytes, at most ${MAX_BYTES} (Cloudflare's text binding limit)`);
  const { start, end } = locate(text, env);
  return text.slice(0, start) + JSON.stringify(JSON.stringify(images)) + text.slice(end);
}

/** The Worker's schema (src/upstream/live-images.ts, src/api/images.ts): an invalid list disables every image. */
export function validate(images: BootImage[], env: string): void {
  const fail = (why: string) => {
    throw new Error(`env ${env} VM_BOOT_IMAGES: ${why}`);
  };
  if (!Array.isArray(images)) fail("not a list");
  if (images.length > MAX_ENTRIES) fail(`${images.length} entries, at most ${MAX_ENTRIES}`);
  if (new Set(images.map((i) => i.id)).size !== images.length) fail("duplicate ids");
  for (const i of images) {
    const keys = Object.keys(i).filter((k) => k !== "inputs_sha256" && k !== "large" && k !== "rolloutPct").sort().join(",");
    if (keys !== "displayName,id,revision,services,snapshotId") fail(`${i.id}: fields ${Object.keys(i).sort().join(",")}`);
    if (i.inputs_sha256 !== undefined && !SHA256.test(i.inputs_sha256)) fail(`${i.id}: bad inputs_sha256`);
    // 100 is written as no field: the Worker reads 100 and an absent field the same (every team).
    if ("rolloutPct" in i && !validRolloutPct(i.rolloutPct)) fail(`${i.id}: bad rolloutPct ${String(i.rolloutPct)}`);
    // The Worker drops a malformed large image and keeps the entry; this tool never writes one.
    if ("large" in i && !validLarge(i.large, i.snapshotId)) fail(`${i.id}: bad large`);
    if (!/^[a-z][a-z0-9-]*$/u.test(i.id) || i.id.length > 63) fail(`bad id ${i.id}`);
    if (!/^[A-Za-z0-9][A-Za-z0-9._-]*$/u.test(i.revision) || i.revision.length > 64) fail(`${i.id}: bad revision`);
    if (i.displayName.length < 1 || i.displayName.length > 100 || [...i.displayName].some((c) => c.charCodeAt(0) < 32 || c.charCodeAt(0) === 127))
      fail(`${i.id}: bad displayName`);
    if (i.snapshotId.length < 1 || i.snapshotId.length > 256 || i.snapshotId === "." || i.snapshotId === ".." || /[^\x21-\x7e]/u.test(i.snapshotId))
      fail(`${i.id}: bad snapshotId`);
    if (i.services.length < 1 || i.services.length > 32 || i.services.some((s) => !/^[a-z][a-z0-9-]{0,39}$/u.test(s))) fail(`${i.id}: bad services`);
  }
}

const SHA256 = /^[0-9a-f]{64}$/u;
const validRolloutPct = (v: unknown): v is number => Number.isInteger(v) && (v as number) >= 0 && (v as number) < 100;

/** The shares a staged image steps through, the cloud-machine channel's ring (scripts/ci/cmux-machine-channel.py). */
export const ROLLOUT_STEPS = [1, 10, 50, 100] as const;

/** --rollout-pct as approve takes it: an integer 0-100; 100 lists the image for every team (no field). */
export function parseRolloutPct(raw: string): number | undefined {
  if (raw === "") return undefined;
  if (!/^[0-9]{1,3}$/u.test(raw) || Number(raw) > 100) throw new Error(`--rollout-pct must be an integer 0-100, not ${JSON.stringify(raw)}`);
  const pct = Number(raw);
  return pct === 100 ? undefined : pct;
}

/** Whether the Worker source beside this wrangler.jsonc decodes an entry's `rolloutPct`: an older one refuses the list. */
export function workerTakesRolloutPct(wrangler: string): boolean {
  try {
    return /^\s*rolloutPct: Schema\.optional\(/mu.test(readFileSync(path.join(path.dirname(wrangler), "src/upstream/live-images.ts"), "utf8"));
  } catch {
    return false;
  }
}

export type Widen = { text: string; image: string; from: number | null; to: number | null; widened: boolean; reason: string };

/**
 * Steps production's first entry's rolloutPct to the next of ROLLOUT_STEPS, and drops the field at 100. Changes
 * nothing when the first entry has no rolloutPct (it already boots for every team) or when `hold` names a reason
 * (the staged image is not yet green in production).
 */
export function widen(text: string, hold = ""): Widen {
  const prod = locate(text, "production").images;
  const first = prod[0];
  if (first === undefined) return { text, image: "", from: null, to: null, widened: false, reason: "production lists no image" };
  const from = first.rolloutPct ?? null;
  if (from === null) return { text, image: first.id, from, to: null, widened: false, reason: `${first.id} already boots for every team` };
  if (hold) return { text, image: first.id, from, to: from, widened: false, reason: `held at ${from}%: ${hold}` };
  const to = ROLLOUT_STEPS.find((s) => s > from) ?? 100;
  const { rolloutPct: _old, ...rest } = first;
  const next: BootImage = to >= 100 ? rest : { ...rest, rolloutPct: to };
  return { text: replaceList(text, "production", [next, ...prod.slice(1)]), image: first.id, from, to, widened: true, reason: `${first.id} ${from}% -> ${to}%` };
}
const SNAPSHOT_ID = /^sh-[0-9a-f]{32}$/u;

/** A large image as the Worker takes it (src/upstream/live-images.ts Variant): its own snapshot and a whole size. */
function validLarge(large: unknown, imageSnapshot: string): large is LargeVariant {
  if (typeof large !== "object" || large === null) return false;
  const l = large as Record<string, unknown>;
  const whole = (v: unknown, max: number) => typeof v === "number" && Number.isInteger(v) && v >= 1 && v <= max;
  return (
    Object.keys(l).sort().join(",") === "diskMib,memoryMib,snapshotId,vcpus" &&
    typeof l["snapshotId"] === "string" && SNAPSHOT_ID.test(l["snapshotId"]) && l["snapshotId"] !== imageSnapshot &&
    whole(l["vcpus"], 64) && whole(l["memoryMib"], 1_048_576) && whole(l["diskMib"], 4_194_304)
  );
}

/** Whether the Worker source beside this wrangler.jsonc decodes an entry's `large` (src/upstream/live-images.ts). */
export function workerTakesLarge(wrangler: string): boolean {
  try {
    return /^\s*large: Schema\.optional\(/mu.test(readFileSync(path.join(path.dirname(wrangler), "src/upstream/live-images.ts"), "utf8"));
  } catch {
    return false;
  }
}

/**
 * The candidate's large image as an entry lists it, or undefined: only one whose own smoke passed (the bake records
 * `large` in channel-dev.json only then, and this checks it again), with its own snapshot and a whole size.
 */
export function largeOf(candidate: Candidate): LargeVariant | undefined {
  const l = candidate.large;
  if (typeof l !== "object" || l === null || l.smoke?.result !== "PASSED" || typeof l.snapshot_id !== "string") return undefined;
  const size = l.size ?? {};
  const large = { snapshotId: l.snapshot_id, vcpus: size.vcpu, memoryMib: Number(size.mem_gib) * 1024, diskMib: Number(size.disk_gib) * 1024 };
  return validLarge(large, candidate.snapshot_id) ? large : undefined;
}

/** Drops the oldest auto-rolled entries past KEEP_AUTO; `newestFirst` says which end of the list is newest. */
export function trimAuto(images: BootImage[], newestFirst: boolean, keep: readonly string[] = [], keepAuto = KEEP_AUTO): BootImage[] {
  const ordered = newestFirst ? images : [...images].reverse();
  let seen = 0;
  // An image cmux-platform pins (platformPins) is never trimmed and does not count toward KEEP_AUTO.
  const kept = ordered.filter((i) => !i.id.startsWith(AUTO_PREFIX) || keep.includes(i.id) || ++seen <= keepAuto);
  return newestFirst ? kept : kept.reverse();
}

export type Candidate = {
  snapshot_id: string; lock_sha256: string; run: number; source_sha?: string; smoke?: { detail?: string }; cmux_tui?: { commit?: string }; inputs_sha256?: string;
  /** The bake's large image, when it made one and its own smoke passed (cloud-vm-image-bake.yml, input large_image). */
  large?: { snapshot_id?: string; size?: { vcpu?: number; mem_gib?: number; disk_gib?: number }; smoke?: { result?: string } };
};

/**
 * cmux-platform's fallback image (fallback-image.json): what its CLOUD_VM_API_IMAGE pin names in every environment, the
 * image a create boots before that isolate has read cmux-vm's list, and the image a create that recorded the pin boots
 * after. It must stay listed (a recorded pin the list no longer names fails as cloud.provider.image_withdrawn) and must
 * connect and update itself on the current channel. An auto-rolled entry leaves the lists within KEEP_AUTO rolls, and
 * the newest hand-approved one was cloud-native-bd31f93-rd022 (11-07), whose cmux-host ran the session host binary as the
 * relay ticket command (#37770) and whose updater refuses the channel's machine/ URLs (#42308): a machine booted from it
 * never connects (cmuxterm-hq probe cloud-chat-replies-staging, 2026-11-17T14:03:17Z). So every roll writes this entry
 * into both lists when it is missing, under a hand-approved id that trimAuto and rollback never take out. Moving the
 * fallback: a newer smoked roll's entry here (a new id), then cmux-platform's pin once a roll has listed it.
 */
export const FALLBACK_FILE = path.join(ROOT, "images/cmux-vm/fallback-image.json");

export function fallbackImage(file = FALLBACK_FILE): Omit<BootImage, "services"> {
  const fallback = JSON.parse(readFileSync(file, "utf8")) as Omit<BootImage, "services">;
  if (fallback.id.startsWith(AUTO_PREFIX)) throw new Error(`${fallback.id}: the fallback needs a hand-approved id, never ${AUTO_PREFIX}*`);
  validate([{ ...fallback, services: [...SERVICES.production] }], "fallback");
  return fallback;
}

/**
 * `images` with the fallback entry, when it is missing, where the hand-approved entries meet the auto-rolled ones: after
 * production's rolls (it boots its first entry) and before staging's (it boots its last), so no environment boots it.
 */
export function withFallback(images: BootImage[], env: Env, fallback = fallbackImage()): BootImage[] {
  if (images.some((i) => i.id === fallback.id)) return images;
  const auto = (i: BootImage) => i.id.startsWith(AUTO_PREFIX);
  const found = env === "production" ? images.findIndex((i) => !auto(i)) : images.findIndex(auto);
  const at = found < 0 ? images.length : found;
  return [...images.slice(0, at), { ...fallback, services: [...SERVICES[env]] }, ...images.slice(at)];
}

/**
 * cmux-platform's CLOUD_VM_API_IMAGE pins, from its wrangler.jsonc text (every environment, each id once): the image a
 * create boots before its isolate reads a list, and the one a create that recorded the pin boots after. A pin a list no
 * longer names fails as cloud.provider.image_withdrawn (production, 2026-11-20: cloud-native-auto-9d5f6bd6-44156090531-1,
 * trimmed by KEEP_AUTO), so approve and rollback keep every pin listed.
 */
export function platformPins(text: string): string[] {
  const pins = [...text.matchAll(/"CLOUD_VM_API_IMAGE"\s*:\s*"([^"]+)"/gu)].map((m) => m[1]!);
  return [...new Set(pins)];
}

/**
 * The approved entry for a baked candidate: production first, staging last (its order is append-only).
 *
 * The entry's large image is listed only in LARGE_ENVS. Older entries keep theirs while the list fits (each is about
 * 106 bytes of a 5,120 byte binding) and lose them first when it does not. It is never
 * a gate: when the list would not fit with it, the entry is listed without it and creates grow as before. `large`
 * says whether it was listed.
 */
export function approve(text: string, entry: BootImage, keep: readonly string[] = [], rolloutPct?: number): { text: string; previousFirst: string; large: boolean } {
  if (rolloutPct !== undefined && !validRolloutPct(rolloutPct)) throw new Error(`rolloutPct must be an integer 0-99, not ${rolloutPct}`);
  const prod = locate(text, "production").images;
  const staging = locate(text, "staging").images;
  if (prod.some((i) => i.id === entry.id) || staging.some((i) => i.id === entry.id)) throw new Error(`${entry.id} is already approved`);
  const fallback = fallbackImage();
  const { large, ...plain } = entry;
  const fits = (images: BootImage[]) => Buffer.byteLength(JSON.stringify(images), "utf8") <= MAX_BYTES;
  const lists = (withLarge: boolean, keepOlder: boolean, keepAuto: number) => {
    // Only production's first entry is staged (the Worker reads rolloutPct there); staging boots its last entry.
    const staged = (env: Env) => (env === "production" && rolloutPct !== undefined ? { rolloutPct } : {});
    const listed = (env: Env): BootImage => ({ ...(withLarge && LARGE_ENVS.includes(env) ? entry : plain), services: [...SERVICES[env]], ...staged(env) });
    // A staged entry a newer roll moves down is no longer first, where alone the Worker reads its share: drop it.
    const unstaged = (images: BootImage[]) => images.map(({ rolloutPct: _share, ...i }) => i);
    const older = (env: Env, images: BootImage[]) => unstaged(LARGE_ENVS.includes(env) && !keepOlder ? images.map(({ large: _dropped, ...i }) => i) : images);
    return {
      production: withFallback(trimAuto([listed("production"), ...older("production", prod)], true, keep, keepAuto), "production", fallback),
      staging: withFallback(trimAuto([...older("staging", staging), listed("staging")], false, keep, keepAuto), "staging", fallback),
    };
  };
  // An entry that stays listed keeps its large image while the list fits: a create journaled on it and retried after
  // this roll's deploy must find the same snapshot (the Worker refuses to boot another one). The older ones go first
  // when the list is too long, then this entry's.
  //
  // Only when no list fits at KEEP_AUTO rolls does each keep fewer, oldest unpinned roll first, down to this roll
  // alone. A pinned roll does not count toward KEEP_AUTO, so with one pinned a list holds KEEP_AUTO + 1 rolls: at about
  // 376 bytes each, production came to 5,150 bytes and every promote threw (roll 45625813906, 2026-11-25). A
  // hand-approved entry, a pin and this roll are never trimmed.
  const wants = large !== undefined;
  const variants = (n: number) => [lists(wants, true, n), lists(wants, false, n), lists(false, false, n)];
  let next = variants(KEEP_AUTO)[2]!;
  let at = -1;
  for (let n = KEEP_AUTO; n >= 1 && at < 0; n--) {
    const tries = variants(n);
    at = tries.findIndex((t) => fits(t.production) && fits(t.staging));
    if (at >= 0) next = tries[at]!;
  }
  const listLarge = wants && at >= 0 && at < 2;
  for (const [before, after, env] of [[prod, next.production, "production"], [staging, next.staging, "staging"]] as const) {
    for (const id of keep) {
      if (before.some((i) => i.id === id) && !after.some((i) => i.id === id)) throw new Error(`approve would take cmux-platform's pinned ${id} out of ${env}'s list`);
    }
  }
  let out = replaceList(text, "production", next.production);
  out = replaceList(out, "staging", next.staging);
  return { text: out, previousFirst: prod[0]?.id ?? "", large: listLarge };
}

/** One roll's record (rolls/<run id>.json on the branch cloud-image-rolls), as far as it says whether its image boots. */
export type RollRecord = {
  production?: { green?: boolean; boot_image?: string; smoke_done_at?: string };
  /** What a rollback's settle saw of this image as production's first, by run id (cmux-vm.yml image-roll-settle). */
  rollback_boots?: Record<string, { image?: string; ok?: boolean; at?: string }>;
};

/** Whether the newest thing its record says about `id` is that production booted it. No record is no proof. */
export function bootedGreen(record: RollRecord | undefined, id: string): boolean {
  const seen = Object.values(record?.rollback_boots ?? {}).filter((b) => b.image === id).map((b) => ({ ok: b.ok === true, at: b.at ?? "" }));
  if (record?.production?.green === true && record.production.boot_image === id) seen.push({ ok: true, at: record.production.smoke_done_at ?? "" });
  return seen.sort((a, b) => (a.at < b.at ? -1 : 1)).at(-1)?.ok ?? false;
}

/** The roll run an auto-rolled image's id names, "" for a hand-approved one. */
export const rollRunOf = (id: string): string => (id.startsWith(AUTO_PREFIX) ? (/-([0-9]{1,20})-[0-9]+$/u.exec(id)?.[1] ?? "") : "");

/**
 * The listed images production has booted green: by their roll's record, and cmux-platform's pins (its pin moves only to a
 * proven image) unless a newer record says it failed. The fallback image counts too. Another hand-approved entry does
 * not: the old ones no longer connect (FALLBACK_FILE).
 */
export function provenImages(text: string, pins: readonly string[], record: (run: string) => RollRecord | undefined): Set<string> {
  const listed = new Set((["production", "staging"] as const).flatMap((env) => locate(text, env).images.map((i) => i.id)));
  const proven = new Set<string>([fallbackImage().id]);
  for (const id of listed) {
    const run = rollRunOf(id);
    const known = run === "" ? undefined : record(run);
    const failed = Object.values(known?.rollback_boots ?? {}).some((b) => b.image === id && b.ok === false);
    if (bootedGreen(known, id) || (pins.includes(id) && !failed)) proven.add(id);
  }
  return proven;
}

/** `images` with the proven ones where the environment boots, each group in its old order (newest first), `failed` last. */
export function provenFirst(images: BootImage[], env: Env, proven: ReadonlySet<string>, failed = ""): BootImage[] {
  const newestFirst = BOOT_ENTRY[env] === "first";
  const ordered = newestFirst ? images : [...images].reverse();
  const rank = (i: BootImage) => (i.id === failed ? 2 : proven.has(i.id) ? 0 : 1);
  const out = [0, 1, 2].flatMap((r) => ordered.filter((i) => rank(i) === r));
  return newestFirst ? out : out.reverse();
}

const unprovenWarning = (id: string) => `no listed image is proven: ${id} boots next and has never booted green in production`;

/**
 * Takes a failed auto-rolled image out of both lists, first or not. A failed image a newer roll sits above stays
 * second only until that newer roll is rolled back, and would then boot again with no check; removing it wherever
 * it is means it can never come back.
 *
 * When it was first, what boots next goes live before any create has tried it there. So the newest proven image goes
 * first, past images whose own roll was never judged (settle's `unjudged`, a cancelled run); an unproven one only when no
 * proven one is left, with a warning. Behind a newer first image the order stays: that roll's own settle judges it.
 */
export function rollback(text: string, id: string, keep: readonly string[] = [], proven?: ReadonlySet<string>): { text: string; rolledBack: boolean; reason: string; nowFirst: string; warning?: string } {
  const prod = locate(text, "production").images;
  const first = prod[0]?.id ?? "";
  if (!id.startsWith(AUTO_PREFIX)) return { text, rolledBack: false, reason: `${id} is not an auto-rolled image`, nowFirst: first };
  if (keep.includes(id)) return { text, rolledBack: false, reason: `cmux-platform pins ${id} (CLOUD_VM_API_IMAGE); move its pin first`, nowFirst: first };
  const staging = locate(text, "staging").images;
  const inProd = prod.some((i) => i.id === id);
  if (!inProd && !staging.some((i) => i.id === id)) return { text, rolledBack: false, reason: `${id} is in neither list`, nowFirst: first };
  const reorder = first === id && proven !== undefined;
  const without = (env: Env, images: BootImage[]) => {
    const left = images.filter((i) => i.id !== id);
    return reorder ? provenFirst(left, env, proven) : left;
  };
  const nextProd = without("production", prod);
  if (inProd && nextProd.length === 0) return { text, rolledBack: false, reason: `${id} is production's only image`, nowFirst: first };
  let out = inProd ? replaceList(text, "production", nextProd) : text;
  if (reorder || staging.some((i) => i.id === id)) out = replaceList(out, "staging", without("staging", staging));
  const nowFirst = nextProd[0]?.id ?? "";
  if (!nowFirst) return { text: out, rolledBack: true, reason: `${id} removed from staging; production lists no image and boots its pin`, nowFirst };
  const warning = reorder && !proven.has(nowFirst) ? { warning: unprovenWarning(nowFirst) } : {};
  return { text: out, rolledBack: true, reason: first === id ? `${id} removed; ${nowFirst} boots again` : `${id} removed; ${nowFirst} stays first`, nowFirst, ...warning };
}

/**
 * The image a rollback put first failed its create too: every other image goes before it, the proven ones first. It stays
 * listed (cmux-platform may pin it, and one red create of an image that was green can be the provider's), as the last choice.
 */
export function nextImage(text: string, failed: string, proven: ReadonlySet<string>): { text: string; moved: boolean; reason: string; nowFirst: string; warning?: string } {
  const prod = locate(text, "production").images;
  const first = prod[0]?.id ?? "";
  if (first !== failed) return { text, moved: false, reason: `${failed} is no longer production's first image (${first || "none"} is)`, nowFirst: first };
  if (prod.length < 2) return { text, moved: false, reason: `${failed} is production's only image`, nowFirst: first };
  const next = provenFirst(prod, "production", proven, failed);
  const nowFirst = next[0]!.id;
  const out = replaceList(replaceList(text, "production", next), "staging", provenFirst(locate(text, "staging").images, "staging", proven, failed));
  return { text: out, moved: true, reason: `${failed} failed; ${nowFirst} boots next`, nowFirst, ...(proven.has(nowFirst) ? {} : { warning: unprovenWarning(nowFirst) }) };
}

/**
 * The id carries the run attempt: a re-run of a roll run bakes and gates a new snapshot, a different image, so it
 * gets its own entry rather than colliding with (and being refused as) the first attempt's id. Treating "already
 * approved" as success instead would either drop the re-run's new snapshot or need the same one, which a re-baked
 * candidate never has.
 */
export function rolledImage(candidate: Candidate, revision: string, cmuxTui: string, run: string, attempt: string): BootImage {
  if (!/^sh-[0-9a-f]{32}$/u.test(candidate.snapshot_id)) throw new Error("candidate has no snapshot id");
  if (!/^[0-9a-f]{40}$/u.test(cmuxTui)) throw new Error("no cmux-tui commit");
  if (!/^[0-9]{1,20}$/u.test(run)) throw new Error("bad run id");
  if (!/^[1-9][0-9]{0,3}$/u.test(attempt)) throw new Error("bad run attempt");
  return {
    id: `${AUTO_PREFIX}${cmuxTui.slice(0, 8)}-${run}-${attempt}`,
    revision,
    displayName: `Cloud Native (cmux-tui ${cmuxTui.slice(0, 8)}, image roll ${run}.${attempt})`,
    snapshotId: candidate.snapshot_id,
    services: [],
    // cmux-platform compares it across rolls: equal means only cmux-tui changed, so a spare stays claimable.
    ...(typeof candidate.inputs_sha256 === "string" && SHA256.test(candidate.inputs_sha256) ? { inputs_sha256: candidate.inputs_sha256 } : {}),
    // approve lists it only where LARGE_ENVS says, and only while the list fits.
    ...(largeOf(candidate) === undefined ? {} : { large: largeOf(candidate)! }),
  };
}

// ---- skew: the image carries the binary the channel serves (RFD 0224 phase 4) ----

export const CLOUD_MACHINE_CHANNEL = "https://files.cmux.com/cmux-tui/channels/cloud-machine.json";
/** First-parent commits the image's cmux-tui pin may trail the Cloud machine channel's commit. 0: the same SHA. */
export const MAX_BINARY_SKEW = 0;

/** The commit a Cloud machine channel envelope (`{payload: base64 JSON, ...}`) names, or a bare `{commit}` file's. */
export function channelCommit(text: string): string {
  const doc = JSON.parse(text) as { payload?: unknown; commit?: unknown };
  const inner = typeof doc.payload === "string" ? (JSON.parse(Buffer.from(doc.payload, "base64").toString("utf8")) as { commit?: unknown }) : doc;
  const commit = typeof inner.commit === "string" ? inner.commit : "";
  if (!/^[0-9a-f]{40}$/u.test(commit)) throw new Error("the channel names no 40-hex commit");
  return commit;
}

export type BinarySkew = { imagePin: string; channelCommit: string; same: boolean; behindCommits: number | null; ok: boolean; why: string };

/**
 * The image pin against the channel's commit. BEHIND is the first-parent commit count pin..channel when the pin is an
 * ancestor of it, null when unknown (not in the checkout, or the pin is newer or on another line, which the image roll
 * already guards with behind()). Unknown is not ok unless the two are the same SHA.
 */
export function binarySkew(imagePin: string, channel: string, behind: number | null, maxBehind = MAX_BINARY_SKEW): BinarySkew {
  const same = imagePin === channel;
  if (same) return { imagePin, channelCommit: channel, same, behindCommits: 0, ok: true, why: "the image carries the binary the channel serves" };
  if (behind === null)
    return { imagePin, channelCommit: channel, same, behindCommits: null, ok: false, why: `image pin ${imagePin.slice(0, 12)} is not an ancestor of the channel's ${channel.slice(0, 12)} in this checkout` };
  const ok = behind <= maxBehind;
  return { imagePin, channelCommit: channel, same, behindCommits: behind, ok, why: `image pin ${imagePin.slice(0, 12)} trails the channel's ${channel.slice(0, 12)} by ${behind} commits (at most ${maxBehind})` };
}

function commitsBehind(pin: string, channel: string): number | null {
  for (const c of [pin, channel]) if (!gitOk(["cat-file", "-e", `${c}^{commit}`])) return null;
  if (!gitOk(["merge-base", "--is-ancestor", pin, channel])) return null;
  const n = Number(gitOut(["rev-list", "--first-parent", "--count", `${pin}..${channel}`]));
  return Number.isInteger(n) ? n : null;
}

// ---- check: each environment boots a recent roll ----

/**
 * Which entry of its list each environment's new machines boot: cmux-platform's CLOUD_VM_API_IMAGE_FOLLOW for that
 * environment (src/server/cloud/vmapi/ImageFollow.ts there). Production follows its first entry, where approve() puts a
 * roll; staging (development shares its list) follows its last, where approve() appends one. A reader that took
 * staging's first entry would boot the oldest hand-approved image (ci-41315172830-1), not the roll.
 */
export const BOOT_ENTRY: Record<Env, "first" | "last"> = { production: "first", staging: "last" };
/** How many rolls an environment's boot image may trail production's newest roll (one rollback in flight). */
export const MAX_ROLLS_BEHIND = 1;

/** The image an environment's new machines boot, by BOOT_ENTRY; "" when its list is empty. */
export function bootedImage(text: string, env: Env): string {
  const images = locate(text, env).images;
  const entry = BOOT_ENTRY[env] === "first" ? images[0] : images[images.length - 1];
  return entry?.id ?? "";
}

/**
 * Each environment's boot image, and how many rolls it trails production's newest roll (production's auto-rolled
 * entries, newest first). An image that is no roll at all, or a roll production no longer lists, trails every listed
 * roll. Production with no rolled entry has nothing to trail: every environment is 0 behind.
 */
export function bootDrift(text: string, maxBehind = MAX_ROLLS_BEHIND): { env: Env; image: string; behind: number; ok: boolean }[] {
  const rolls = locate(text, "production").images.filter((i) => i.id.startsWith(AUTO_PREFIX)).map((i) => i.id);
  return (Object.keys(BOOT_ENTRY) as Env[]).map((env) => {
    const image = bootedImage(text, env);
    const at = rolls.indexOf(image);
    const behind = rolls.length === 0 ? 0 : at < 0 ? rolls.length : at;
    return { env, image, behind, ok: behind <= maxBehind };
  });
}

// ---- settle: after a roll or rollback commit's production deploy and product smoke ----

/** Production deploys a rollback gets: its commit's own push deploy, then at most 2 dispatched retries. */
export const ROLLBACK_DEPLOYS = 3;

export type SettleInput = {
  kind: "roll" | "rollback";
  /** The image the roll put first, or the one the rollback took out. */
  image: string;
  /** needs.deploy-production.result: success, failure, cancelled (a manual cancel or a timeout) or skipped. */
  deploy: string;
  /** The product create step's outcome in smoke-production ("" when it did not run). */
  product: string;
  /** The image the product create booted ("" when it did not run). */
  bootImage: string;
  /**
   * Whether smoke-production ran any step (its gate step's output; false when the job died before its first step,
   * as a self-hosted runner that lost the server does). Absent counts as ran: only a known no-start retries.
   */
  smokeRan?: boolean;
  /**
   * Whether deploy-production's Worker deploy step ran (its `worker_deploy` output, the step's outcome; false when a
   * step before it failed: the ordering gate's 53300 on 2026-11-28, roll 46184101136). Absent counts as ran: only a
   * known no-start retries.
   */
  workerDeployRan?: boolean;
  /**
   * Whether the product create failed on the VM provider, not the image: a 503 ServiceUnavailable whose cause is a
   * provider call that got no response, before any VM existed (smoke-production's `create_unavailable` output,
   * written by workers/cmux-vm/scripts/smoke-product.ts). Absent counts as not.
   */
  createUnavailable?: boolean;
  /** Production's first entry in the deployed commit's wrangler.jsonc. */
  deployedFirst: string;
  /** Production's first entry at the feat-cmux-next tip now. */
  tipFirst: string;
  /** Whether the image is in either VM_BOOT_IMAGES list at the feat-cmux-next tip now. */
  tipHas: boolean;
  /** How many images production's list has at the tip. Absent counts as more than one. */
  tipCount?: number;
  /** Whether the image is in production's list in the deployed commit. */
  deployedHas: boolean;
  /** Whether the image is in staging's list in the deployed commit. */
  deployedStagingHas: boolean;
  /** Rollback only: which production deploy of the rollback this was, 1 for the rollback commit's own. */
  attempt: number;
};
export type SettleOutcome = "green" | "superseded" | "unjudged" | "rollback" | "verified" | "retry" | "next" | "rollback_failed";
export type Settle = {
  outcome: SettleOutcome;
  reason: string;
  nextAttempt: number;
  /** A rollback only: what this deploy's create says about the image it was to boot, kept in that image's own record. */
  judged?: { image: string; ok: boolean };
};

/**
 * A roll: green only when the deploy and the product create are green and the create booted this image. A deploy
 * that never ran (skipped: the check before it failed, as a hung checkout did for 6fde033d, 2026-11-26) with no
 * create is deployed again, up to ROLLBACK_DEPLOYS deploys (so is one that failed before its Worker deploy step), and so is a deploy whose smoke job never ran a step (a
 * lost runner). A roll that a newer one overtook before anything tried its image is unjudged: nothing is known against
 * it, so it stays listed, unproven, and only the newer roll is settled. Anything else (failed, cancelled, timed out, skipped
 * past the bound, another image booted) rolls back while the image is in either list
 * at the tip, first or not: a failed image a newer roll sits above would boot again the moment that newer roll is
 * rolled back. Only an image already gone from both lists (superseded) needs nothing. A cancelled deploy alone
 * proves nothing: the production deploy queue never cancels a running deploy, so a cancel is a person or a
 * timeout, and the image may be live.
 *
 * A rollback: verified when its deploy and product create are green, the deployed production list no longer has
 * the rolled-back image and the create booted the deployed first entry. When the create failed on that image, the next
 * deploy is of the next proven image (`next`: a commit that moves the failed one back), never of the same one again. A
 * deploy that tried no image (it failed or never ran, the smoke never started, the provider answered 503) is sent again
 * as it is. ROLLBACK_DEPLOYS deploys in all, then rollback_failed: every commit carries its attempt, so it cannot loop.
 */
export function settle(s: SettleInput): Settle {
  const done = (outcome: SettleOutcome, reason: string, nextAttempt = 0): Settle => ({ outcome, reason, nextAttempt });
  const seen = `deploy ${s.deploy || "none"}, product smoke ${s.product || "not run"}, booted ${s.bootImage || "nothing"}`;
  const smokeGreen = s.deploy === "success" && s.product === "success";
  if (s.kind === "roll") {
    if (smokeGreen && s.bootImage === s.image && s.deployedFirst === s.image) return done("green", `${s.image} booted in production (${seen})`);
    if (!s.tipHas) return done("superseded", `${seen}; ${s.image} is already in neither list at the tip (production's first is ${s.tipFirst || "none"})`);
    // A newer roll overtook this one before its image was tried: this run's deploy already listed the newer image first
    // and the create booted that one, or the deploy never ran and the newer roll deploys the list anyway. Calling that red
    // took a good image out of the fallbacks (cloud-native-auto-e1890dd7, 2026-12-26, run 51919513964).
    const overtaken = (first: string) => first !== "" && first !== s.image;
    if (smokeGreen && overtaken(s.deployedFirst) && s.bootImage === s.deployedFirst)
      return done("unjudged", `${s.image} was not tried: ${s.deployedFirst} is ahead of it in the deployed list and booted (${seen}); it stays listed`);
    // The production deploy never ran (its check failed or hung first) and no create booted anything: production
    // still serves the last deploy, so nothing is known about the image. Deploy the roll again, as a rollback's
    // retry does; only ROLLBACK_DEPLOYS deploys that all never ran roll it back.
    // So did a deploy job that failed before its Worker deploy step (the ordering gate found the database full,
    // 53300, roll 46184101136 on 2026-11-28): the Worker was never touched.
    const neverDeployed = s.deploy === "skipped" || (s.deploy === "failure" && s.workerDeployRan === false);
    if (neverDeployed && s.product === "" && overtaken(s.tipFirst))
      return done("unjudged", `${s.image} was not tried: its production deploy did not run and ${s.tipFirst} is ahead of it at the tip (${seen}); it stays listed`);
    if (neverDeployed && s.product === "" && s.attempt < ROLLBACK_DEPLOYS)
      return done("retry", `${s.image}'s production deploy did not run on deploy ${s.attempt} of ${ROLLBACK_DEPLOYS} (${seen}); deploying the roll again`, s.attempt + 1);
    // The deploy ran but smoke-production never ran a step (99de33e5-45840828684-1, 2026-11-26: its runner lost the
    // server during setup): the image is live and untested, not red. Deploy and smoke it again within the same bound;
    // a smoke that started and failed, at any step, still rolls back.
    if (s.deploy === "success" && s.smokeRan === false && s.product === "" && s.attempt < ROLLBACK_DEPLOYS)
      return done("retry", `${s.image}'s production smoke never started on deploy ${s.attempt} of ${ROLLBACK_DEPLOYS} (${seen}); deploying and smoking the roll again`, s.attempt + 1);
    // The deploy ran and the smoke's create got the provider's 503 before any VM existed (cloud-native-auto-617b0a89,
    // 2026-12-14, run 49372874033: `vm-provider.recoverCreateVm (no response)` while journey-production booted the same
    // image green): nothing booted, so nothing is known against the image. Deploy and smoke it again within the same
    // bound; a create that failed any other way, or a VM that failed to boot, still rolls back.
    if (s.deploy === "success" && s.product === "failure" && s.createUnavailable === true && s.bootImage === "" && s.attempt < ROLLBACK_DEPLOYS)
      return done("retry", `${s.image}'s production smoke create got the provider's 503 before any VM existed on deploy ${s.attempt} of ${ROLLBACK_DEPLOYS} (${seen}); deploying and smoking the roll again`, s.attempt + 1);
    return done("rollback", `${s.image} is not proven in production (${seen})`);
  }
  if (smokeGreen && !s.deployedHas && s.deployedFirst !== "" && s.bootImage === s.deployedFirst)
    return { ...done("verified", `rollback of ${s.image}: ${s.deployedFirst} boots in production again (${seen})`), judged: { image: s.deployedFirst, ok: true } };
  // Production lists no image (it boots the platform's pin) and the rollback only took the image out of staging:
  // no production create can boot a "first entry", so the deployed lists are the proof. A failed deploy still retries.
  if (s.deploy === "success" && s.deployedFirst === "" && !s.deployedHas && !s.deployedStagingHas)
    return done("verified", `rollback of ${s.image}: gone from both lists in the deployed commit; production lists no image and boots its pin (${seen})`);
  const failed = s.deploy === "success" && s.product === "failure" && s.smokeRan !== false && s.createUnavailable !== true
    && !s.deployedHas && s.deployedFirst !== "" && (s.bootImage === "" || s.bootImage === s.deployedFirst);
  const judged = failed ? { judged: { image: s.deployedFirst, ok: false } } : {};
  if (failed && s.attempt < ROLLBACK_DEPLOYS && s.tipFirst === s.deployedFirst && (s.tipCount ?? 2) > 1)
    return { ...done("next", `rollback of ${s.image}: ${s.deployedFirst} failed on deploy ${s.attempt} of ${ROLLBACK_DEPLOYS} too (${seen}); the next proven image goes first`, s.attempt + 1), ...judged };
  if (s.attempt < ROLLBACK_DEPLOYS) return { ...done("retry", `rollback of ${s.image} not verified on deploy ${s.attempt} of ${ROLLBACK_DEPLOYS} (${seen}); deploying again`, s.attempt + 1), ...judged };
  return { ...done("rollback_failed", `rollback of ${s.image} not verified after ${ROLLBACK_DEPLOYS} production deploys (${seen}); production's first is ${s.deployedFirst || "none"}`), ...judged };
}

// ---- plan ----

/** The checkout plan reads git in (--repo; this repository by default). */
let gitCwd = ROOT;
const git = (args: string[]) => spawnSync("git", args, { cwd: gitCwd, encoding: "utf8", timeout: 120_000 });
const gitOk = (args: string[]) => git(args).status === 0;
const gitOut = (args: string[]) => {
  const r = git(args);
  if (r.status !== 0) throw new Error(`git ${args.join(" ")}: ${r.stderr.trim()}`);
  return r.stdout.trim();
};

/**
 * The line of a failed pin-cmux-tui.ts that says why. Bun ends an uncaught throw with its own banner
 * ("Bun v1.4.4 (Linux x64)"), so the last stderr line named Bun, not the error: roll 46211767997 (2026-11-29 01:40Z)
 * read "cmux-tui 25866b365996 is not published for the image: Bun v1.4.4 (Linux x64)" for a build the Cloud machine
 * channel was serving, and the same pin passed by hand an hour later. The error line wins; else the last line that is
 * not the banner or a stack frame.
 */
export function pinError(stderr: string): string {
  const lines = stderr.split("\n").map((l) => l.trim()).filter(Boolean);
  const error = lines.find((l) => /^(error:|\w*Error\b)/u.test(l));
  if (error) return error;
  const rest = lines.filter((l) => !/^Bun v\d/u.test(l) && !/^at\s/u.test(l) && !/^\d+\s*\|/u.test(l));
  return rest.pop() ?? "no stderr";
}

export type FixCommit = { sha: string; mergedAt: string; subject: string };
const FIX_LIMIT = 100;
const fixCommits = (range: string, paths: string[]): FixCommit[] => {
  const r = git(["log", "--first-parent", `--max-count=${FIX_LIMIT}`, "--format=%H%x1f%cI%x1f%s", range, "--", ...paths]);
  if (r.status !== 0) return [];
  return r.stdout.split("\n").filter(Boolean).map((line) => {
    const [sha, mergedAt, subject] = line.split("\x1f");
    return { sha: sha!, mergedAt: mergedAt!, subject: subject! };
  });
};

/** Subjects of the roll's own bot commits: they change the lock (an image input) but are the bake's output, not input. */
export const ROLL_COMMIT_SUBJECT = /^cmux-vm: image (roll|rollback|widen) /u;

/**
 * Image-input commits on TIP's first-parent line that no promoted roll baked, newest first: those after the newest
 * roll commit's Image-Roll-Source trailer (the commit its bake checked out), less the roll's own commits. A roll
 * commit from before the trailer counts as its own source. No roll commit on TIP: none (nothing to bound the range).
 */
export function unbakedImageChanges(tip: string): FixCommit[] {
  const last = git(["log", "--first-parent", "-1", "--format=%H%x1f%(trailers:key=Image-Roll-Source,valueonly,separator=)", "-E", "--grep", "^cmux-vm: image roll ", tip]);
  const [rollSha, source] = (last.status === 0 ? last.stdout.trim() : "").split("\x1f");
  if (!rollSha) return [];
  const from = source && /^[0-9a-f]{40}$/u.test(source.trim()) && gitOk(["cat-file", "-e", `${source.trim()}^{commit}`]) ? source.trim() : rollSha;
  return fixCommits(`${from}..${tip}`, IMAGE_PATHS).filter((c) => !ROLL_COMMIT_SUBJECT.test(c.subject));
}

export type Plan = { roll: boolean; reason: string; pin: string; cmuxTui: string; dryRun: boolean; fixes: FixCommit[]; fixesTruncated: boolean };

/**
 * What a plan means for the run: "rolled" bakes; "not-rolled" is a routine no-op (nothing new, already pinned, off);
 * "stuck" is a no-op because something failed (a pin that would not fetch, no commit list, no published build), so the
 * image falls behind. Run 46211767997 was "stuck" and read green with one summary line; the workflow now writes
 * NOT ROLLED and a warning for it, a notice for "not-rolled", and neither fails the run.
 */
export type Outcome = "rolled" | "not-rolled" | "stuck";
const STUCK = [/could not be pinned/u, /no commit list after the pin/u, /newest commits after the pin has a published build/u];
export function outcomeOf(p: Pick<Plan, "roll" | "reason">): Outcome {
  if (p.roll) return "rolled";
  return STUCK.some((r) => r.test(p.reason)) ? "stuck" : "not-rolled";
}

export function modeOf(text: string): "off" | "dry-run" | "live" {
  const mode = (JSON.parse(text) as { mode?: unknown }).mode;
  if (mode === "off" || mode === "dry-run" || mode === "live") return mode;
  throw new Error(`auto-roll.json mode must be off, dry-run or live, not ${String(mode)}`);
}

function pinnedCmuxTui(lockText: string): string {
  const lock = JSON.parse(lockText) as { programs?: Array<{ name: string; version: string }> };
  const version = lock.programs?.find((p) => p.name === "cmux-tui")?.version ?? "";
  if (!/^[0-9a-f]{40}$/u.test(version)) throw new Error("the lock pins no cmux-tui commit");
  return version;
}

/**
 * The cmux-tui commit a gated candidate was baked with, read from the lock at promote time.
 *
 * A bake takes about 40 min, and on a busy feat-cmux-next the tip's image inputs lock often moves meanwhile.
 * Refusing then (rc 4) threw away a smoke-passed image that is still newer than production, and the next roll
 * raced the same way, so the production image stayed hours behind (cloud-image lag, 2026-11-29: run
 * 46262440884 refused at 13:06Z). The candidate is promoted instead, named for the cmux-tui it was baked with
 * (its own record, not the moved lock's pin). The push that moved the lock started its own roll, which bakes
 * the rest. `cmuxTui` is "" only when the lock moved and the candidate does not record its cmux-tui, since the
 * image cannot be named then. `moved` says why the lock differs, or is "" when it matches.
 */
export function bakedCmuxTui(candidate: Candidate, lockText: string): { cmuxTui: string; moved: string } {
  const digest = createHash("sha256").update(lockText).digest("hex");
  if (digest === candidate.lock_sha256) return { cmuxTui: pinnedCmuxTui(lockText), moved: "" };
  const commit = candidate.cmux_tui?.commit ?? "";
  const why = `the lock here (${digest.slice(0, 12)}) is not the lock the image was baked from (${candidate.lock_sha256.slice(0, 12)}); the tip moved its image inputs`;
  if (!/^[0-9a-f]{40}$/u.test(commit)) return { cmuxTui: "", moved: `${why}, and the candidate records no cmux-tui commit` };
  return { cmuxTui: commit, moved: `${why}: promoting the baked image (cmux-tui ${commit.slice(0, 12)}); the roll the move started bakes the rest` };
}

/**
 * Why PIN must not roll onto the tip whose lock pins PINNED ("" when it may): PIN is older. plan() refuses an older
 * build only against the pin at plan time, and a newer roll can land while this one bakes. Roll 44191283358's
 * re-run (attempt 2, 2026-11-18) promoted cmux-tui 6c776483 at 04:53Z, 23 min after roll 44224051230 had put
 * ecd5f536 first: image-roll-push.sh wrote the older pin over the tip's newer one and approve() put it first in
 * production. Fails closed like plan(): a shallow checkout or a commit the checkout lacks throws.
 */
function behindTip(pin: string, pinned: string): string {
  if (!/^[0-9a-f]{40}$/u.test(pin)) throw new Error("--pin must be 40 hex");
  if (pin === pinned) return "";
  if (gitOut(["rev-parse", "--is-shallow-repository"]) !== "false") throw new Error("behind needs full history; the checkout is shallow (fetch-depth: 0)");
  for (const commit of [pin, pinned]) {
    if (!gitOk(["cat-file", "-e", `${commit}^{commit}`])) throw new Error(`cmux-tui ${commit.slice(0, 12)} is not in this checkout; fetch it first`);
  }
  if (!gitOk(["merge-base", "--is-ancestor", pin, pinned])) return "";
  return `cmux-tui ${pin.slice(0, 12)} is older than the tip's pinned ${pinned.slice(0, 12)}: a newer roll landed while this one baked`;
}

/**
 * The newest published cmux-tui build (files.cmux.com's latest manifest) when a push roll may pin it: on TIP, newer
 * than PINNED and carrying other binaries. Otherwise pin "" (keep the lock's), with why. Never throws: a push roll
 * whose lookup fails still bakes its image change on the pinned build, as before.
 *
 * latest/ tracks main, not feat-cmux-next. When it names a build that is not on TIP, the newest feat-cmux-next build
 * with a published commit manifest is pinned instead (publishedOnTip). 2026-11-27: latest/ named main's 3bb7a878, so
 * every push roll from 00:28Z to 04:00Z kept the lock's 348e8a8a ("latest build 3bb7a878c526 is not on HEAD") while
 * feat-cmux-next builds to f7b548a5 were published; only a dispatched roll could move the pin, and the Cloud image
 * lock sat 182 min behind main (bound 120).
 */
async function newestPublished(pinned: string, tip: string, lock: string): Promise<{ pin: string; why: string }> {
  const keep = (why: string) => ({ pin: "", why: `cmux-tui stays ${pinned.slice(0, 12)} (${why})` });
  const r = spawnSync("bun", [path.join(ROOT, "images/cmux-vm/pin-cmux-tui.ts"), "--latest", "--lock", lock], { encoding: "utf8", timeout: 180_000 });
  if (r.status !== 0) return keep(`latest build unreadable: ${(r.stderr ?? "").trim().split("\n").pop() ?? ""}`);
  let latest: { commit?: unknown; unchanged?: unknown };
  try {
    latest = JSON.parse(r.stdout) as { commit?: unknown; unchanged?: unknown };
  } catch {
    return keep("latest build answered no JSON");
  }
  const commit = typeof latest.commit === "string" ? latest.commit : "";
  if (!/^[0-9a-f]{40}$/u.test(commit)) return keep("latest build names no commit");
  if (commit === pinned || latest.unchanged === true) return keep(`latest build ${commit.slice(0, 12)} carries the pinned binaries`);
  if (gitOut(["rev-parse", "--is-shallow-repository"]) !== "false") return keep("shallow checkout");
  if (!gitOk(["cat-file", "-e", `${pinned}^{commit}`]) || !gitOk(["cat-file", "-e", `${commit}^{commit}`])) return keep(`latest build ${commit.slice(0, 12)} or the pin is not in this checkout`);
  if (!gitOk(["merge-base", "--is-ancestor", commit, tip])) {
    const onTip = await publishedOnTip(pinned, tip, lock);
    if (onTip.commit === "") return keep(`latest build ${commit.slice(0, 12)} is not on ${tip}; ${onTip.why}`);
    if (onTip.unchanged) return keep(`newest build on ${tip}, ${onTip.commit.slice(0, 12)}, carries the pinned binaries`);
    return { pin: onTip.commit, why: `cmux-tui ${onTip.commit.slice(0, 12)}, the newest build published on ${tip} (pinned ${pinned.slice(0, 12)}; latest build ${commit.slice(0, 12)} is not on ${tip})` };
  }
  if (gitOk(["merge-base", "--is-ancestor", commit, pinned])) return keep(`latest build ${commit.slice(0, 12)} is not newer`);
  return { pin: commit, why: `cmux-tui ${commit.slice(0, 12)}, the newest published build (pinned ${pinned.slice(0, 12)})` };
}

/**
 * First-parent commits of TIP after PINNED that publishedOnTip may ask files.cmux.com about, newest first. 2026-11-27:
 * at 40, push roll 45961450781 (07:52Z) kept cmux-tui f7b548a5 (02:41Z, 516 commits back) because publishing lagged
 * from 06:26Z: the newest published build, 3894c456, was 185 commits deep, so none of the 40 asked had one and the
 * guest fix e7dcf033 waited for a build it could not see. The whole range is asked, up to this bound.
 */
export const PUBLISHED_PROBE_LIMIT = 2000;
/** pin-cmux-tui.ts --commit lookups publishedOnTip runs at once. */
export const PUBLISHED_PROBE_PARALLEL = 16;

/** pin-cmux-tui.ts --commit CANDIDATE's answer when its build is published, else null. Never rejects. */
function probePublished(candidate: string, lock: string): Promise<{ commit: string; unchanged: boolean } | null> {
  return new Promise((resolve) => {
    let stdout = "";
    const child = spawn("bun", [path.join(ROOT, "images/cmux-vm/pin-cmux-tui.ts"), "--commit", candidate, "--lock", lock], { stdio: ["ignore", "pipe", "ignore"] });
    const timer = setTimeout(() => child.kill("SIGKILL"), 60_000);
    child.stdout.setEncoding("utf8");
    child.stdout.on("data", (chunk: string) => (stdout += chunk));
    child.on("error", () => {
      clearTimeout(timer);
      resolve(null);
    });
    child.on("close", (code) => {
      clearTimeout(timer);
      if (code !== 0) return resolve(null);
      try {
        const out = JSON.parse(stdout) as { commit?: unknown; unchanged?: unknown };
        resolve(out.commit === candidate ? { commit: candidate, unchanged: out.unchanged === true } : null);
      } catch {
        resolve(null);
      }
    });
  });
}

/**
 * The newest first-parent commit of TIP after PINNED whose cmux-tui build files.cmux.com publishes (pin-cmux-tui.ts
 * --commit reads its manifest, or its Cloud machine build under machine/ (MACHINE_BUILD); a commit with neither
 * answers non-zero), at most PUBLISHED_PROBE_LIMIT asked, PUBLISHED_PROBE_PARALLEL at a time, newest batch first.
 * Builds coalesce, so most commits have none. commit "" with why when none is found.
 */
async function publishedOnTip(pinned: string, tip: string, lock: string): Promise<{ commit: string; unchanged: boolean; why: string }> {
  const list = git(["rev-list", "--first-parent", `--max-count=${PUBLISHED_PROBE_LIMIT}`, `${pinned}..${tip}`]);
  if (list.status !== 0) return { commit: "", unchanged: false, why: `no commit list after the pin: ${list.stderr.trim()}` };
  const commits = list.stdout.split("\n").filter((c) => /^[0-9a-f]{40}$/u.test(c));
  for (let i = 0; i < commits.length; i += PUBLISHED_PROBE_PARALLEL) {
    const batch = await Promise.all(commits.slice(i, i + PUBLISHED_PROBE_PARALLEL).map((c) => probePublished(c, lock)));
    const hit = batch.find((b) => b !== null);
    if (hit) return { ...hit, why: "" };
  }
  return { commit: "", unchanged: false, why: `none of the ${commits.length} newest commits after the pin has a published build` };
}

/** Where plan() reads the Cloud machine channel: --channel, else CMUX_CLOUD_MACHINE_CHANNEL, else files.cmux.com. A URL or a file. */
async function readChannel(where: string): Promise<string> {
  if (!/^https?:\/\//u.test(where)) return readFileSync(where, "utf8");
  const res = await fetch(`${where}${where.includes("?") ? "&" : "?"}plan=${Date.now()}`, { signal: AbortSignal.timeout(30_000) });
  if (!res.ok) throw new Error(`HTTP ${res.status}`);
  return res.text();
}

/**
 * RFD 0224 phase 4, images from the binary's SHA: a push roll pins the commit the Cloud machine channel serves running
 * VMs, so a new VM boots the same cmux-tui the in-VM updater would install. 2026-11-28 17:48Z: the lock pinned
 * c6cd14b5 while the channel served 632a901e, 629 commits newer (`auto-roll.ts skew`). The same guards as
 * newestPublished: on TIP, never older than the pin, published for the image. The channel's commit equal to the pin
 * keeps the pin (the image already carries the channel's binary). null when the channel is unreadable or its commit
 * fails a guard, and the caller falls back to the newest published build, as before.
 */
async function channelPin(pinned: string, tip: string, lock: string, where: string): Promise<{ pin: string; why: string } | null> {
  let commit: string;
  try {
    commit = channelCommit(await readChannel(where));
  } catch {
    return null;
  }
  const short = commit.slice(0, 12);
  if (commit === pinned) return { pin: "", why: `cmux-tui stays ${pinned.slice(0, 12)} (the Cloud machine channel serves it)` };
  if (gitOut(["rev-parse", "--is-shallow-repository"]) !== "false") return null;
  if (!gitOk(["cat-file", "-e", `${commit}^{commit}`]) || !gitOk(["cat-file", "-e", `${pinned}^{commit}`])) return null;
  if (!gitOk(["merge-base", "--is-ancestor", commit, tip])) return null;
  if (gitOk(["merge-base", "--is-ancestor", commit, pinned])) return null;
  const published = await probePublished(commit, lock);
  if (published === null) return null;
  if (published.unchanged) return { pin: "", why: `cmux-tui stays ${pinned.slice(0, 12)} (the Cloud machine channel's ${short} carries the pinned binaries)` };
  return { pin: commit, why: `cmux-tui ${short}, the commit the Cloud machine channel serves (pinned ${pinned.slice(0, 12)})` };
}

async function plan(opts: { event: string; commit: string; before: string; dryRun: string; tip: string; lock: string; channel: string }): Promise<Plan> {
  const mode = modeOf(readFileSync(MODE_FILE, "utf8"));
  const dryRun = opts.dryRun === "true" ? true : opts.dryRun === "false" ? false : mode !== "live";
  const pinned = pinnedCmuxTui(readFileSync(opts.lock, "utf8"));
  const none = (reason: string): Plan => ({ roll: false, reason, pin: "", cmuxTui: pinned, dryRun, fixes: [], fixesTruncated: false });
  if (mode === "off" && opts.event !== "dispatch") return none("images/cmux-vm/auto-roll.json says off");

  if (opts.event === "push") {
    // An image change landed (the trigger's paths). The bake also takes the newest published cmux-tui build when it
    // is on the tip and newer than the pin: a push roll that kept the pin re-baked a stale build. 2026-11-26: the
    // lock pinned 99de33e5 (13:23Z) while builds to 97bd0527 (16:35Z) were published, the 16:52Z push roll promoted
    // 99de33e5 again, and push roll 45862819601 failed its Agent tools probe on that old acpmux; NOW's Cloud
    // image lag sat past its bound until a dispatch roll re-pinned. Any doubt about the newer build keeps the pin.
    const range = /^[0-9a-f]{40}$/u.test(opts.before) && !/^0+$/u.test(opts.before) ? `${opts.before}..${opts.commit}` : `${opts.commit}~1..${opts.commit}`;
    const fixes = fixCommits(range, IMAGE_PATHS);
    if (fixes.length === 0) return none(`no commit in ${range} changes the image inputs`);
    const newer = (await channelPin(pinned, opts.tip, opts.lock, opts.channel)) ?? (await newestPublished(pinned, opts.tip, opts.lock));
    const reason = `image inputs changed in ${range}; ${newer.why}`;
    return { roll: true, reason, pin: newer.pin, cmuxTui: newer.pin || pinned, dryRun, fixes, fixesTruncated: fixes.length >= FIX_LIMIT };
  }
  if (opts.event === "newest") {
    // The cadence tick (main's cloud-vm-image-roll-tick-dispatch.yml, every 20 min): the newest build, picked as a
    // push roll picks it, then every guard of a build roll below. A roll started only by a build's dispatch or an
    // image push left the lock where the last good roll put it when a roll failed or a request never came:
    // 2026-11-28 the lock pinned c6cd14b5 from 09:21Z to 18:48Z (11.2 h behind at promotion) and 11 of 19 rolls
    // failed with nothing to retry them until the next trigger. Nothing newer: nothing rolls.
    const newer = (await channelPin(pinned, opts.tip, opts.lock, opts.channel)) ?? (await newestPublished(pinned, opts.tip, opts.lock));
    if (newer.pin === "") {
      // No newer build, but image inputs no promoted roll baked: rebake the tip with the pinned cmux-tui. A push roll
      // waits in the one shared concurrency group, and GitHub keeps one waiting run per group, so a later request
      // replaces it before its plan runs. 2026-12-01 04:30Z: this tick's dispatch 46576213112 replaced push roll
      // 46576095314 for #70928's smoke fix, then planned "cmux-tui stays", and no later roll baked the fix.
      const unbaked = dryRun ? [] : unbakedImageChanges(opts.tip);
      if (unbaked.length === 0) return none(newer.why);
      return {
        roll: true,
        reason: `${unbaked.length} image-input commit(s) after the last promoted roll's source are not baked yet; ${newer.why}`,
        pin: "",
        cmuxTui: pinned,
        dryRun,
        fixes: unbaked,
        fixesTruncated: unbaked.length >= FIX_LIMIT,
      };
    }
    opts = { ...opts, commit: newer.pin };
  }
  if (opts.commit === "") {
    if (opts.event !== "dispatch") return none("no commit");
    return { roll: true, reason: "dispatched: rebake the tip's image inputs with the pinned cmux-tui", pin: "", cmuxTui: pinned, dryRun, fixes: [], fixesTruncated: false };
  }
  if (!/^[0-9a-f]{40}$/u.test(opts.commit)) throw new Error("--commit must be 40 hex");
  const commit = opts.commit;
  // Every ancestry answer below needs real history and the pin: a shallow checkout cuts ancestry at its boundary,
  // so is-ancestor can answer "not on the branch" for a build that is, or "not older" for an older one. Either
  // missing fails the plan instead of deciding.
  if (gitOut(["rev-parse", "--is-shallow-repository"]) !== "false") throw new Error("plan needs full history; the checkout is shallow (fetch-depth: 0)");
  if (!gitOk(["cat-file", "-e", `${pinned}^{commit}`])) throw new Error(`the pinned cmux-tui ${pinned.slice(0, 12)} is not in this checkout; fetch it before planning`);
  // Only a build of the branch itself rolls (the exact head a journey ran on), never a lane branch's.
  if (!gitOk(["merge-base", "--is-ancestor", commit, opts.tip])) return none(`${commit} is not on ${opts.tip}`);
  if (commit === pinned) return none(`cmux-tui ${commit.slice(0, 12)} is already pinned`);
  // Never back: an older build than the pinned one does not roll.
  if (gitOk(["merge-base", "--is-ancestor", commit, pinned])) return none(`${commit.slice(0, 12)} is older than the pinned ${pinned.slice(0, 12)}`);

  // What the build would change in the lock (files.cmux.com only); unchanged binaries roll nothing.
  const pin = spawnSync("bun", [path.join(ROOT, "images/cmux-vm/pin-cmux-tui.ts"), "--commit", commit, "--lock", opts.lock], { encoding: "utf8", timeout: 180_000 });
  if (pin.status !== 0) return none(`cmux-tui ${commit.slice(0, 12)} could not be pinned (pin-cmux-tui.ts exit ${pin.status ?? pin.signal}): ${pinError(pin.stderr ?? "")}`);
  if ((JSON.parse(pin.stdout) as { unchanged: boolean }).unchanged) return none(`cmux-tui ${commit.slice(0, 12)} carries the pinned binaries`);

  const base = gitOk(["merge-base", "--is-ancestor", pinned, commit]) ? pinned : gitOut(["merge-base", pinned, commit]);
  const fixes = fixCommits(`${base}..${commit}`, ["cmux-tui"]);
  return {
    roll: true,
    reason: `cmux-tui ${commit.slice(0, 12)} changes the image's cmux-tui (pinned ${pinned.slice(0, 12)})`,
    pin: commit,
    cmuxTui: commit,
    dryRun,
    fixes,
    fixesTruncated: fixes.length >= FIX_LIMIT,
  };
}

// ---- CLI ----

function arg(argv: string[], name: string, fallback?: string): string {
  const i = argv.indexOf(name);
  const value = i >= 0 ? argv[i + 1] : fallback;
  if (value === undefined) throw new Error(`${name} is required`);
  return value;
}

/** --platform-wrangler PATH: cmux-platform's root wrangler.jsonc, whose CLOUD_VM_API_IMAGE pins approve and rollback keep. */
function pinsFrom(rest: string[]): string[] {
  const file = rest.includes("--platform-wrangler") ? arg(rest, "--platform-wrangler") : "";
  if (!file) return [];
  const pins = platformPins(readFileSync(file, "utf8"));
  if (pins.length === 0) throw new Error(`${file} names no CLOUD_VM_API_IMAGE: not cmux-platform's wrangler.jsonc`);
  return pins;
}

/** Reads one roll's record at `ref` (the branch cloud-image-rolls, fetched); none for "", a missing or an unread one. */
function recordReader(ref: string): (run: string) => RollRecord | undefined {
  return (run) => {
    const shown = ref === "" ? undefined : git(["show", `${ref}:rolls/${run}.json`]);
    if (shown?.status !== 0) return undefined;
    try {
      return JSON.parse(shown.stdout) as RollRecord;
    } catch {
      return undefined;
    }
  };
}

async function main(argv: string[]): Promise<number> {
  const [command, ...rest] = argv;
  const wrangler = arg(rest, "--wrangler", DEFAULT_WRANGLER);
  const lock = arg(rest, "--lock", DEFAULT_LOCK);
  if (command === "plan") {
    gitCwd = path.resolve(arg(rest, "--repo", ROOT));
    const result = await plan({
      event: arg(rest, "--event"),
      commit: arg(rest, "--commit", ""),
      before: arg(rest, "--before", ""),
      dryRun: arg(rest, "--dry-run", "auto"),
      tip: arg(rest, "--tip", "HEAD"),
      lock,
      channel: arg(rest, "--channel", process.env.CMUX_CLOUD_MACHINE_CHANNEL || CLOUD_MACHINE_CHANNEL),
    });
    console.log(JSON.stringify({ ...result, outcome: outcomeOf(result) }, null, 2));
    return 0;
  }
  if (command === "behind") {
    gitCwd = path.resolve(arg(rest, "--repo", ROOT));
    const reason = behindTip(arg(rest, "--pin"), pinnedCmuxTui(readFileSync(lock, "utf8")));
    console.log(JSON.stringify({ behind: reason !== "", reason }, null, 2));
    return reason ? 3 : 0;
  }
  if (command === "approve") {
    const candidate = JSON.parse(readFileSync(arg(rest, "--candidate"), "utf8")) as Candidate;
    const lockText = readFileSync(lock, "utf8");
    const baked = bakedCmuxTui(candidate, lockText);
    if (baked.cmuxTui === "") {
      console.error(`approve: ${baked.moved}`);
      return 4;
    }
    if (baked.moved) console.error(`approve: ${baked.moved}`);
    const rolled = rolledImage(candidate, arg(rest, "--revision"), baked.cmuxTui, arg(rest, "--run"), arg(rest, "--attempt"));
    // The list is deployed with the Worker source beside it (cmux's, or cmux-platform's copy with --wrangler). A
    // Worker from before the large image refuses the whole list over one unknown field, so it is listed only there.
    const takesLarge = workerTakesLarge(wrangler);
    if (rolled.large !== undefined && !takesLarge) console.error(`approve: ${rolled.id} is listed without its large image: the Worker beside ${wrangler} does not take one`);
    const { large: _large, ...withoutLarge } = rolled;
    const entry: BootImage = takesLarge ? rolled : withoutLarge;
    const before = readFileSync(wrangler, "utf8");
    let rolloutPct = parseRolloutPct(arg(rest, "--rollout-pct", ""));
    if (rolloutPct !== undefined && !workerTakesRolloutPct(wrangler)) {
      console.error(`approve: ${entry.id} is listed for every team: the Worker beside ${wrangler} does not take rolloutPct`);
      rolloutPct = undefined;
    }
    const { text, previousFirst, large } = approve(before, entry, pinsFrom(rest), rolloutPct);
    writeFileSync(wrangler, text);
    if (entry.large !== undefined && !large) console.error(`approve: ${entry.id} is listed without its large image: staging's VM_BOOT_IMAGES would pass ${MAX_BYTES} bytes with it`);
    console.log(JSON.stringify({ image: { id: entry.id, revision: entry.revision, snapshotId: entry.snapshotId }, previousFirst, large, rolloutPct: rolloutPct ?? 100 }, null, 2));
    return 0;
  }
  if (command === "rollback" || command === "next") {
    const before = readFileSync(wrangler, "utf8");
    const pins = pinsFrom(rest);
    const proven = provenImages(before, pins, recordReader(arg(rest, "--records-ref", "")));
    const { text, ...said } = command === "rollback" ? rollback(before, arg(rest, "--image"), pins, proven) : nextImage(before, arg(rest, "--image"), proven);
    if (text !== before) writeFileSync(wrangler, text);
    console.log(JSON.stringify(said, null, 2));
    return 0;
  }
  if (command === "widen") {
    const before = readFileSync(wrangler, "utf8");
    const result = widen(before, arg(rest, "--hold", ""));
    if (result.widened && !rest.includes("--dry-run")) writeFileSync(wrangler, result.text);
    console.log(JSON.stringify({ widened: result.widened, image: result.image, from: result.from, to: result.to, reason: result.reason }, null, 2));
    return 0;
  }
  if (command === "settle") {
    const kind = arg(rest, "--kind");
    if (kind !== "roll" && kind !== "rollback") throw new Error("--kind must be roll or rollback");
    const image = arg(rest, "--image");
    const lists = (file: string) => {
      const text = readFileSync(file, "utf8");
      return { prod: locate(text, "production").images.map((i) => i.id), staging: locate(text, "staging").images.map((i) => i.id) };
    };
    const tip = lists(wrangler);
    const deployed = lists(arg(rest, "--deployed-wrangler"));
    const attempt = Number(arg(rest, "--attempt", "1"));
    if (!Number.isInteger(attempt) || attempt < 1) throw new Error("--attempt must be a positive integer");
    const input: SettleInput = {
      kind,
      image,
      deploy: arg(rest, "--deploy", ""),
      product: arg(rest, "--product", ""),
      bootImage: arg(rest, "--boot-image", ""),
      // --smoke-ran is smoke-production's gate output: "true"/"false" when its first step ran, "" when no step did.
      smokeRan: arg(rest, "--smoke-ran", "unknown") !== "",
      // --worker-deploy is deploy-production's worker_deploy output (the Worker deploy step's outcome): "" or "skipped"
      // when the step never ran; absent reads as ran.
      workerDeployRan: !["", "skipped"].includes(arg(rest, "--worker-deploy", "unknown")),
      // --create-unavailable is smoke-production's create_unavailable output: "true" only for the provider's 503.
      createUnavailable: arg(rest, "--create-unavailable", "") === "true",
      deployedFirst: deployed.prod[0] ?? "",
      tipFirst: tip.prod[0] ?? "",
      tipHas: tip.prod.includes(image) || tip.staging.includes(image),
      tipCount: tip.prod.length,
      deployedHas: deployed.prod.includes(image),
      deployedStagingHas: deployed.staging.includes(image),
      attempt,
    };
    console.log(JSON.stringify({ ...settle(input), deployedFirst: input.deployedFirst, tipFirst: input.tipFirst }, null, 2));
    return 0;
  }
  if (command === "check") {
    const max = Number(arg(rest, "--max-behind", String(MAX_ROLLS_BEHIND)));
    if (!Number.isInteger(max) || max < 0) throw new Error("--max-behind must be a non-negative integer");
    const drift = bootDrift(readFileSync(wrangler, "utf8"), max);
    console.log(JSON.stringify(drift, null, 2));
    for (const d of drift.filter((x) => !x.ok))
      console.error(`check: ${d.env} boots ${d.image || "no image"} (its ${BOOT_ENTRY[d.env]} entry), ${d.behind} rolls behind production's newest; at most ${max}`);
    return drift.every((d) => d.ok) ? 0 : 1;
  }
  if (command === "skew") {
    gitCwd = path.resolve(arg(rest, "--repo", ROOT));
    const max = Number(arg(rest, "--max-behind", String(MAX_BINARY_SKEW)));
    if (!Number.isInteger(max) || max < 0) throw new Error("--max-behind must be a non-negative integer");
    const file = arg(rest, "--channel", "");
    let text: string;
    if (file) text = readFileSync(file, "utf8");
    else {
      const res = await fetch(`${CLOUD_MACHINE_CHANNEL}?skew=${Date.now()}`, { signal: AbortSignal.timeout(30_000) });
      if (!res.ok) throw new Error(`${CLOUD_MACHINE_CHANNEL}: HTTP ${res.status}`);
      text = await res.text();
    }
    const pin = pinnedCmuxTui(readFileSync(lock, "utf8"));
    const chan = channelCommit(text);
    const skew = binarySkew(pin, chan, pin === chan ? 0 : commitsBehind(pin, chan), max);
    console.log(JSON.stringify(skew, null, 2));
    if (!skew.ok) console.error(`skew: ${skew.why}`);
    return skew.ok ? 0 : 1;
  }
  console.error("usage: auto-roll.ts plan|approve|widen|rollback|next|settle|check|skew ... (see the header)");
  return 2;
}

const isEntryPoint = process.argv[1] !== undefined && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url);
if (isEntryPoint) process.exit(await main(process.argv.slice(2)));
