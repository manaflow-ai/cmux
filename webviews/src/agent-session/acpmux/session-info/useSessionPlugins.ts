import { useMemo, useState } from "react";
import type { Summary } from "./environmentSectionModel";

// Claude Code reports mods among plugins. This inventory belongs to the attached chat,
// including when the harness cannot toggle tools. Never infer it from installed files.
export function useSessionPlugins(summary?: Summary) {
  const tools = summary?.tools;
  const names = useMemo(() => {
    const seen = new Set<string>();
    for (const tool of tools ?? []) {
      if (tool.kind !== "plugin" || !tool.enabled || tool.name === tool.id) continue;
      const name = tool.name.trim();
      if (name) seen.add(name);
    }
    return [...seen];
  }, [tools]);
  const [expanded, setExpanded] = useState<string>();
  const session = summary?.sessionId;
  const open = !!session && expanded === session;
  return { names, open, toggle: () => setExpanded(open ? undefined : session) };
}
