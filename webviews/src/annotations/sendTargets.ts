// The targets a viewer's send dock offers (ViewerSendDock.tsx), as the host answers them: the window's
// chats and terminals, and Chief, with the one the routing picks as the default.

export type SendTarget = { id: string; kind: "chat" | "terminal" | "chief"; name: string };
export type SendTargets = { targets: readonly SendTarget[]; default: string };

/** The list the host answered, when it is one. */
export function sendTargetsOf(value: unknown): SendTargets | null {
  const raw = (value ?? {}) as { targets?: unknown; default?: unknown };
  if (!Array.isArray(raw.targets) || typeof raw.default !== "string") return null;
  const targets = raw.targets.flatMap((item: unknown) => {
    const target = (item ?? {}) as Partial<SendTarget>;
    if (typeof target.id !== "string" || typeof target.name !== "string") return [];
    if (target.kind !== "chat" && target.kind !== "terminal" && target.kind !== "chief") return [];
    return [{ id: target.id, kind: target.kind, name: target.name.slice(0, 80) }];
  });
  return { targets, default: raw.default };
}

/** The target a Send goes to: the one picked while it is still listed, else the routing's. */
export function currentTarget(list: SendTargets | null, picked: string | undefined): SendTarget | undefined {
  if (!list) return undefined;
  return list.targets.find((item) => item.id === picked) ?? list.targets.find((item) => item.id === list.default);
}
