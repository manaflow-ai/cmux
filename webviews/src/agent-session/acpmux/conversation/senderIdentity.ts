// Who sent another agent's message, as acpmux's sender record says (prompt_provenance.rs
// `sender_record`: `verification`, `harness`, and for a broker-relayed message `relay`), and the
// name the transcript draws for it. An older acpmux wrote what it could not verify into the name
// itself (hub/inbox.rs `display_sender`: "gcp-agent-lane-2/lock-proof-routes (self-declared,
// unauthenticated)"), and the thread's label too ("#36125 (self-declared, unauthenticated)"). Leo,
// 2026-11-07: "Why does it say blah blah unauthenticated? ... Why does it say it's self-declared if
// we can just detect the thing?" The name reads bare; a sender the daemon could not verify gets a
// small marker by its name (UnverifiedMark.tsx), never words in the name. Every surface that names a
// sender (the received line, the inbox thread, the minimap's sender, the waiting group) reads it here.

/// The words an older acpmux appended to a name it could not verify.
const UNVERIFIED_SUFFIX = /\s*\(self-declared, unauthenticated\)\s*$/i;
const UNVERIFIED_LITERAL = "(self-declared, unauthenticated)";
const UNVERIFIED_LEN = UNVERIFIED_LITERAL.length;

/// How acpmux knows the sender: `verified` by its session, `declared` (it only named itself with
/// `--from`), `legacy` (a record from before it said).
export type SenderVerification = "verified" | "declared" | "legacy";

/// A broker-relayed message's relay (the new sender record's `relay`).
export type SenderRelay = { by?: string; machine?: string; session?: string };

export type SenderRecord = {
  verification?: SenderVerification;
  /// The sender's harness family (`claude`, `codex`, `gemini`, ...), for its mark.
  harness?: string;
  relay?: SenderRelay;
  /// The name the sender declared (`--from`), as acpmux kept it: never cut, so a reader that opens
  /// the sender's chat by its record (an agent chip) finds it.
  label?: string;
  /// The sender's session, when acpmux knows it.
  session?: string;
};

/// A relayed sender's address (`MACHINE/SESSION`, the relay's `--relayed-from`), whole: the chat its
/// chip asks for. acpmux's label for it is cut to `fromAgent`'s 64 characters (prompt_provenance.rs
/// `relayed_label`), so two sessions sharing their first 64 read as one there (cmux#38642 review).
export const relayAddress = (relay: SenderRelay | undefined): string | undefined =>
  relay?.machine && relay.session ? `${relay.machine}/${relay.session}` : undefined;

function trimAsciiFast(name: string): string {
  const len = name.length;
  if (len === 0) return name;
  const first = name.charCodeAt(0);
  const last = name.charCodeAt(len - 1);
  return first > 32 && first < 128 && last > 32 && last < 128 ? name : name.trim();
}

/// `name` without the unverified suffix an older acpmux wrote into it, and whether it had one.
export function bareSender(name: string): { name: string; declared: boolean } {
  const len = name.length;
  if (len === 0) return { name: "", declared: false };
  const last = name.charCodeAt(len - 1);
  // Fast reject: almost all sender names are already trimmed ASCII and do not end with ')'.
  if (last > 32 && last < 128) {
    if (last !== 41) {
      const first = name.charCodeAt(0);
      return { name: first > 32 && first < 128 ? name : name.trim(), declared: false };
    }
    if (len >= UNVERIFIED_LEN && name.endsWith(UNVERIFIED_LITERAL)) {
      return { name: name.slice(0, len - UNVERIFIED_LEN).trim(), declared: true };
    }
  } else {
    const trimmed = name.trim();
    const tLen = trimmed.length;
    if (tLen === 0 || trimmed.charCodeAt(tLen - 1) !== 41) return { name: trimmed, declared: false };
    if (tLen >= UNVERIFIED_LEN && trimmed.endsWith(UNVERIFIED_LITERAL)) {
      return { name: trimmed.slice(0, tLen - UNVERIFIED_LEN).trim(), declared: true };
    }
  }
  const bare = name.replace(UNVERIFIED_SUFFIX, "");
  return { name: trimAsciiFast(bare), declared: bare !== name };
}

/// `name` as the transcript draws it: bare.
export function senderName(name: string): string {
  const len = name.length;
  if (len === 0) return "";
  const last = name.charCodeAt(len - 1);
  if (last > 32 && last < 128) {
    if (last !== 41) {
      const first = name.charCodeAt(0);
      return first > 32 && first < 128 ? name : name.trim();
    }
    if (len >= UNVERIFIED_LEN && name.endsWith(UNVERIFIED_LITERAL)) {
      return name.slice(0, len - UNVERIFIED_LEN).trim();
    }
  } else {
    const trimmed = name.trim();
    const tLen = trimmed.length;
    if (tLen === 0 || trimmed.charCodeAt(tLen - 1) !== 41) return trimmed;
    if (tLen >= UNVERIFIED_LEN && trimmed.endsWith(UNVERIFIED_LITERAL)) {
      return trimmed.slice(0, tLen - UNVERIFIED_LEN).trim();
    }
  }
  return trimAsciiFast(name.replace(UNVERIFIED_SUFFIX, ""));
}

function word(value: unknown): string | undefined {
  if (typeof value !== "string" || value.length === 0) return undefined;
  const first = value.charCodeAt(0);
  const last = value.charCodeAt(value.length - 1);
  if (first > 32 && first < 128 && last > 32 && last < 128) return value;
  const trimmed = value.trim();
  return trimmed.length > 0 ? trimmed : undefined;
}

/// acpmux's sender record (a thread's or a message's `sender`), or nothing when it carries none.
export function senderRecord(value: unknown): SenderRecord | undefined {
  if (!value || typeof value !== "object" || Array.isArray(value)) return undefined;
  const r = value as Record<string, unknown>;
  const verification: SenderVerification | undefined =
    r.verification === "verified" || r.verification === "declared" || r.verification === "legacy"
      ? r.verification
      : r.authenticated === true
        ? "verified"
        : // acpmux said it could not prove the sender, with or without a declared label.
          r.labelDeclared === true || r.authenticated === false
          ? "declared"
          : undefined;
  const label = word(r.label);
  const senderSession = word(r.session);
  const harness = word(r.harness);
  const rawRelay = r.relay;
  const hasRelay = !!rawRelay && typeof rawRelay === "object";
  if (!verification && !label && !senderSession && !harness && !hasRelay) return undefined;
  const record: SenderRecord = {};
  if (verification) record.verification = verification;
  if (label) record.label = label;
  if (senderSession) record.session = senderSession;
  if (harness) record.harness = harness;
  if (hasRelay) {
    const relay = rawRelay as Record<string, unknown>;
    const by = word(relay.by);
    const machine = word(relay.machine);
    const session = word(relay.session);
    const outRelay: SenderRelay = {};
    if (by) outRelay.by = by;
    if (machine) outRelay.machine = machine;
    if (session) outRelay.session = session;
    record.relay = outRelay;
  }
  return record;
}

/// A relay's or a machine's name as acpmux takes it (prompt_provenance.rs `harness_fits`).
function isRelayName(value: unknown): boolean {
  if (typeof value !== "string") return false;
  const len = value.length;
  if (len === 0 || len > 64) return false;
  for (let i = 0; i < len; i++) {
    const c = value.charCodeAt(i);
    if (!((c >= 65 && c <= 90) || (c >= 97 && c <= 122) || (c >= 48 && c <= 57) || c === 46 || c === 95 || c === 45)) {
      return false;
    }
  }
  return true;
}

/// Whether a prompt's provenance carries acpmux's own proof of its sender, as acpmux's sender record
/// reads it (prompt_provenance.rs `sender_record_with_auth`): a session it stamped (`fromSessionId`)
/// or a relay's record of where it took the message (`fromRelay`, its relay and machine well
/// formed). A direct transcript record carries these with no `sender` projection.
export function provenanceAuthenticated(provenance: Record<string, unknown> | undefined): boolean {
  if (!provenance) return false;
  if (word(provenance.fromSessionId)) return true;
  const relay = provenance.fromRelay;
  if (!relay || typeof relay !== "object" || Array.isArray(relay)) return false;
  const r = relay as Record<string, unknown>;
  return isRelayName(r.by) && isRelayName(r.machine);
}

/// Whether acpmux verified a named sender by this host's sender token (`verifiedBy: "host-token"`,
/// acpmux sender_token.rs): one of the owner's own tools, drawn by its name with no mark. Leo,
/// 2026-11-11: "generally the "unverified sender" things should be more verified".
export function hostTokenVerified(provenance: Record<string, unknown> | undefined): boolean {
  return provenance?.verified === true && provenance.verifiedBy === "host-token";
}

/// Whether the transcript marks the sender unverified: its record says it is not verified, or (an
/// older acpmux with no `verification`) its name carried the suffix.
export function senderUnverified(record: SenderRecord | undefined, declared: boolean): boolean {
  if (record?.verification) return record.verification !== "verified";
  return declared;
}
