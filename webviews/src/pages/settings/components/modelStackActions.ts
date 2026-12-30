// Settings > Models' refresh and a stack row's disconnect (ModelProviderStack.tsx draws the rows), in a plain module
// so the component file exports only components and keeps Fast Refresh.
import { rememberAccountEmails, setAccountLabel } from "../../shared/accountLabels";
import { ACCOUNT_ACTIONS } from "../../shared/signIn/accountSignIn";
import { userMessage } from "../../shared/userMessage";
import { SETTINGS_SENTENCES, type ModelConnection, type ProviderAccount } from "../ops";
import type { SettingsStore } from "../store";
import type { Run } from "./modelConnections";
import type { StackItem } from "./modelStacks";

const HARNESS_REFRESH_PARAMS = { action: "refresh" } as const;
const HARNESS_REFRESH_FAIL = () => ({ ok: false as const });

/** Refreshes both Settings > Models and Swift's cached Harnesses accounts from acpmux. */
export async function refreshModelsAndHarnesses(store: SettingsStore): Promise<void> {
  await Promise.all([store.refreshModels(), store.runHarnesses(HARNESS_REFRESH_PARAMS).catch(HARNESS_REFRESH_FAIL)]);
}

export function isNotFoundText(text: string | undefined): boolean {
  if (!text) return false;
  const lower = text.toLowerCase();
  return (
    lower === "not_found" ||
    lower === "unknown_account" ||
    lower === "unknown_route" ||
    lower.includes("not found") ||
    lower.includes("unknown connection") ||
    lower.includes("unknown account") ||
    lower.includes("must be a listed account") ||
    lower.includes("needs a listed account")
  );
}

export function isNotFoundError(err: unknown): boolean {
  if (!err || typeof err !== "object") return isNotFoundText(typeof err === "string" ? err : undefined);
  const value = err as { code?: unknown; reason?: unknown; message?: unknown };
  return (
    isNotFoundText(typeof value.code === "string" ? value.code : undefined) ||
    isNotFoundText(typeof value.reason === "string" ? value.reason : undefined) ||
    isNotFoundText(typeof value.message === "string" ? value.message : undefined)
  );
}

export function collectMemberIds(members: readonly StackItem[]): string[] {
  const len = members.length;
  if (len === 0) return [];
  if (len === 1) {
    const member = members[0]!;
    if (member.kind === "connection") {
      const cid = member.connection.id;
      const hid = member.harnessAccount?.id;
      return hid && hid !== cid ? [cid, hid] : [cid];
    }
    return [member.account.id];
  }
  const ids = new Set<string>();
  for (let i = 0; i < len; i += 1) {
    const member = members[i]!;
    if (member.kind === "connection") {
      ids.add(member.connection.id);
      if (member.harnessAccount) ids.add(member.harnessAccount.id);
    } else {
      ids.add(member.account.id);
    }
  }
  return Array.from(ids);
}

export function familyForSubscription(
  conn: ModelConnection,
  harnessAccount?: ProviderAccount,
): "claude" | "codex" | "antigravity" | null {
  if (conn.families[0] === "claude" || harnessAccount?.family === "claude") return "claude";
  if (conn.families[0] === "codex" || harnessAccount?.family === "codex") return "codex";
  if (conn.families[0] === "antigravity" || harnessAccount?.family === "antigravity") return "antigravity";
  return null;
}

/**
 * Nightly-safe, anti-hydra disconnect across every underlying member of a stack row.
 * Uses `ACCOUNT_ACTIONS.remove` first for non-builtin subscription/harness accounts so removal
 * never fails when Nightly omits `credentialInstance`, disables signed-out built-ins when other
 * accounts remain or a merged group is disconnected, clears local labels/emails, and refreshes
 * both models and harnesses.
 */
/** Native sign-ins the daemon signs out (`sign_out`): the CLI's own logout, or Gemini CLI's OAuth
 * file. Antigravity's goes through its own branch above. */
export const NATIVE_SIGN_OUT_IDS: ReadonlySet<string> = new Set([
  "grok-native-login",
  "cursor-native-login",
  "gemini-login",
  "muse-native-login",
]);

export async function disconnectStackMembers({
  store,
  run,
  members,
  hasOtherStackAccounts,
  cloud,
}: {
  store: SettingsStore;
  run: Run;
  members: readonly StackItem[];
  hasOtherStackAccounts: boolean;
  cloud: boolean;
}): Promise<{ ok: boolean; error?: string }> {
  const inPlace = Array.isArray(store.getSnapshot().accounts?.signInAccounts);
  const isMultiMember = members.length > 1;
  const disableSignedOutBuiltin = isMultiMember || hasOtherStackAccounts;
  const allIds = collectMemberIds(members);

  for (const member of members) {
    const row = member.kind === "connection" ? member.connection : member.account;
    const agy =
      member.kind === "connection"
        ? member.connection.id === "antigravity-login" ||
          (member.connection.kind === "subscription" && member.connection.families.includes("antigravity"))
        : member.account.family === "antigravity" && !member.account.key;
    if (!cloud && agy) {
      const reply = await store.runAccountSignIn({
        action: row.id === "antigravity-login" ? ACCOUNT_ACTIONS.signOut : ACCOUNT_ACTIONS.remove,
        account: row.id,
        provider: "antigravity",
      });
      if (!reply.ok || reply.value.error || reply.value.reason) {
        return {
          ok: false,
          error: userMessage(reply.ok ? (reply.value.error ?? reply.value.reason) : reply.error, SETTINGS_SENTENCES),
        };
      }
      continue;
    }
    if (member.kind === "connection") {
      const conn = member.connection;
      if (conn.kind === "native-login") {
        // The CLI's own sign-in: the daemon runs its logout (`grok logout`, ...).
        if (cloud || !NATIVE_SIGN_OUT_IDS.has(conn.id) || !conn.signedIn) continue;
        const reply = await store.runAccountSignIn({
          action: ACCOUNT_ACTIONS.signOut,
          account: conn.id,
          provider: conn.families[0] ?? conn.provider,
        });
        if (!reply.ok || reply.value.error || reply.value.reason) {
          return {
            ok: false,
            error: userMessage(reply.ok ? (reply.value.error ?? reply.value.reason) : reply.error, SETTINGS_SENTENCES),
          };
        }
        continue;
      }
      const personalConns = store.getSnapshot().models?.personal.connections;
      let live: ModelConnection | undefined;
      if (personalConns) {
        for (let i = 0; i < personalConns.length; i += 1) {
          const c = personalConns[i]!;
          if (c.id === conn.id) {
            live = c;
            break;
          }
        }
      }
      const instance = conn.credentialInstance ?? live?.credentialInstance ?? null;

      if (conn.kind === "claude-login" || conn.kind === "codex-login") {
        if (conn.signedIn) {
          if (conn.kind === "claude-login") {
            const ok = await run({ action: "signOutClaude", cloud });
            if (!ok && !isMultiMember) return { ok: false };
            if (!cloud && disableSignedOutBuiltin) {
              await run({ action: "enable", id: conn.id, on: false });
            }
          } else {
            let signedOut = false;
            if (inPlace) {
              const reply = await store.runAccountSignIn({
                action: ACCOUNT_ACTIONS.signOut,
                account: conn.id,
                provider: "codex",
              });
              if (reply.ok && !reply.value.reason && !reply.value.error) signedOut = true;
            }
            if (!signedOut) {
              await store.runHarnesses({ action: "accountSignOut", account: conn.id });
            }
            if (!cloud && disableSignedOutBuiltin) {
              await run({ action: "enable", id: conn.id, on: false });
            }
          }
        } else if (conn.enabled) {
          await run({ action: "enable", id: conn.id, on: false });
        }
        continue;
      }

      if (conn.kind === "subscription") {
        const family = familyForSubscription(conn, member.harnessAccount);
        let removed = false;
        if (inPlace && family) {
          const reply = await store.runAccountSignIn({
            action: ACCOUNT_ACTIONS.remove,
            account: conn.id,
            provider: family,
          });
          if (reply.ok && !reply.value.error && (!reply.value.reason || isNotFoundText(reply.value.reason))) {
            removed = true;
          }
        }
        if (!removed) {
          const hReply = await store.runHarnesses({ action: "accountRemove", account: conn.id });
          if (hReply.ok) {
            removed = true;
          } else if (isNotFoundError(hReply.error)) {
            if (instance !== null && live) {
              const ok = await run({ action: "remove", id: conn.id, instance });
              if (!ok) return { ok: false };
            }
            removed = true;
          } else if (instance !== null) {
            const ok = await run({ action: "remove", id: conn.id, instance });
            if (!ok) return { ok: false };
            removed = true;
          } else {
            return { ok: false, error: userMessage(hReply.error, SETTINGS_SENTENCES) };
          }
        }
        continue;
      }

      if (conn.endpoint) {
        const reply = await store.runAgents({
          action: "remove",
          id: conn.provider,
          endpointRevision: conn.endpoint.revision,
        });
        if (!reply.ok) {
          if (isMultiMember && isNotFoundError(reply.error)) continue;
          return { ok: false, error: userMessage(reply.error, SETTINGS_SENTENCES) };
        }
        continue;
      }

      const ok = await run({ action: "remove", id: conn.id, instance });
      if (!ok) return { ok: false };
      continue;
    }

    // Harness-only ProviderAccount member.
    const account = member.account;
    const family = account.family === "claude" || account.family === "codex" ? account.family : null;
    if (account.builtin) {
      if (account.signedIn && !account.key) {
        if (account.family === "claude") {
          await run({ action: "signOutClaude", cloud: false });
        } else if (account.family === "codex" && inPlace) {
          const reply = await store.runAccountSignIn({
            action: ACCOUNT_ACTIONS.signOut,
            account: account.id,
            provider: "codex",
          });
          if (!reply.ok || reply.value.reason || reply.value.error) {
            await store.runHarnesses({ action: "accountSignOut", account: account.id });
          }
        } else {
          await store.runHarnesses({ action: "accountSignOut", account: account.id });
        }
        if (disableSignedOutBuiltin) {
          await store.runHarnesses({ action: "accountEnable", account: account.id, on: false });
        }
      } else if (!account.signedIn && account.enabled) {
        await store.runHarnesses({ action: "accountEnable", account: account.id, on: false });
      }
      continue;
    }

    let removed = false;
    if (inPlace && family) {
      const reply = await store.runAccountSignIn({
        action: ACCOUNT_ACTIONS.remove,
        account: account.id,
        provider: family,
      });
      if (reply.ok && !reply.value.error && (!reply.value.reason || isNotFoundText(reply.value.reason))) {
        removed = true;
      }
    }
    if (!removed) {
      const hReply = await store.runHarnesses({ action: "accountRemove", account: account.id });
      if (!hReply.ok && !isNotFoundError(hReply.error)) {
        return { ok: false, error: userMessage(hReply.error, SETTINGS_SENTENCES) };
      }
    }
  }

  if (allIds.length > 0) {
    const clearedEmails: Record<string, null> = {};
    for (const id of allIds) {
      setAccountLabel(id, null);
      clearedEmails[id] = null;
    }
    rememberAccountEmails(clearedEmails);
  }

  if (cloud) {
    await store.refreshModels();
  } else {
    await refreshModelsAndHarnesses(store);
  }
  return { ok: true };
}
