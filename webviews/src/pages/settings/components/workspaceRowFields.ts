// Keys rendered inside the live Sidebar > Workspaces preview & chip picker (`WorkspaceRowPreview.tsx`).
// Kept in a separate `.ts` module so `WorkspaceRowPreview.tsx` and `GroupList.tsx` preserve Fast Refresh.
export const WORKSPACE_ROW_FIELD_KEYS = [
  "sidebar.workspaceRow.directory",
  "sidebar.workspaceRow.branch",
  "sidebar.workspaceRow.agentStatus",
  "sidebar.workspaceRow.pullRequest",
  "sidebar.workspaceRow.notification",
] as const;

export type WorkspaceRowFieldKey = (typeof WORKSPACE_ROW_FIELD_KEYS)[number];

export const WORKSPACE_ROW_FIELD_SET: ReadonlySet<string> = new Set(WORKSPACE_ROW_FIELD_KEYS);
