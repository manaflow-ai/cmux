// The targets a viewer's send dock offers (ViewerSendDock.tsx), as the host answers them: the window's
// chats and terminals, and Chief, with the one the routing picks as the default.

export type SendTarget = { id: string; kind: "chat" | "terminal" | "chief"; name: string };
export type SendTargets = { targets: readonly SendTarget[]; default: string };

/** The list the host answered, when it is one. */
export function sendTargetsOf(value: unknown): SendTargets | null {
  const raw = (value ?? {}) as { targets?: unknown; default?: unknown };
  if (!Array.isArray(raw.targets) || typeof raw.default !== "string") return null;
  const targets: SendTarget[] = [];
  for (let i = 0; i < raw.targets.length; i += 1) {
    const item = raw.targets[i];
    if (!item || typeof item !== "object") continue;
    const target = item as Partial<SendTarget>;
    if (typeof target.id !== "string" || typeof target.name !== "string") continue;
    if (target.kind !== "chat" && target.kind !== "terminal" && target.kind !== "chief") continue;
    targets.push({ id: target.id, kind: target.kind, name: target.name.slice(0, 80) });
  }
  return { targets, default: raw.default };
}

/** The target a Send goes to: the one picked while it is still listed, else the routing's. */
export function currentTarget(list: SendTargets | null, picked: string | undefined): SendTarget | undefined {
  if (!list) return undefined;
  let fallback: SendTarget | undefined;
  const targets = list.targets;
  for (let i = 0; i < targets.length; i += 1) {
    const item = targets[i]!;
    if (picked !== undefined && item.id === picked) return item;
    if (fallback === undefined && item.id === list.default) fallback = item;
  }
  return fallback;
}
