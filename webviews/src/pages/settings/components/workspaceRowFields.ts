// Keys and exact cmux-icons.json vector paths used by Sidebar > Workspaces (`WorkspaceRowPreview.tsx`).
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

export type SidebarIconOp =
  | { readonly d: string; readonly op: "fill" }
  | { readonly d: string; readonly op: "stroke"; readonly w: number };

export const WORKSPACE_ROW_ICONS: Partial<Record<WorkspaceRowFieldKey, readonly SidebarIconOp[]>> = {
  "sidebar.workspaceRow.directory": [
    {
      d: "M3 7.5C3 6.119 4.119 5 5.5 5L9.25 5L11.25 7.25L18.5 7.25C19.881 7.25 21 8.369 21 9.75L21 17.5C21 18.881 19.881 20 18.5 20L5.5 20C4.119 20 3 18.881 3 17.5Z",
      op: "stroke",
      w: 1.5,
    },
  ],
  "sidebar.workspaceRow.branch": [
    { d: "M7 3.5L7 16.25M17 8.75C17 13.75 7 12.25 7 16.25", op: "stroke", w: 1.5 },
    {
      d: "M9.25 18.5C9.25 19.743 8.243 20.75 7 20.75C5.757 20.75 4.75 19.743 4.75 18.5C4.75 17.257 5.757 16.25 7 16.25C8.243 16.25 9.25 17.257 9.25 18.5Z",
      op: "stroke",
      w: 1.5,
    },
    {
      d: "M19.25 6.5C19.25 7.743 18.243 8.75 17 8.75C15.757 8.75 14.75 7.743 14.75 6.5C14.75 5.257 15.757 4.25 17 4.25C18.243 4.25 19.25 5.257 19.25 6.5Z",
      op: "stroke",
      w: 1.5,
    },
  ],
  "sidebar.workspaceRow.pullRequest": [
    {
      d: "M6.5 8L6.5 16M17.5 16L17.5 9.5C17.5 7.843 16.157 6.5 14.5 6.5L11.5 6.5M13.5 4L11 6.5L13.5 9",
      op: "stroke",
      w: 1.5,
    },
    {
      d: "M8.75 5.5C8.75 6.743 7.743 7.75 6.5 7.75C5.257 7.75 4.25 6.743 4.25 5.5C4.25 4.257 5.257 3.25 6.5 3.25C7.743 3.25 8.75 4.257 8.75 5.5Z",
      op: "stroke",
      w: 1.5,
    },
    {
      d: "M8.75 18.5C8.75 19.743 7.743 20.75 6.5 20.75C5.257 20.75 4.25 19.743 4.25 18.5C4.25 17.257 5.257 16.25 6.5 16.25C7.743 16.25 8.75 17.257 8.75 18.5Z",
      op: "stroke",
      w: 1.5,
    },
    {
      d: "M19.75 18.5C19.75 19.743 18.743 20.75 17.5 20.75C16.257 20.75 15.25 19.743 15.25 18.5C15.25 17.257 16.257 16.25 17.5 16.25C18.743 16.25 19.75 17.257 19.75 18.5Z",
      op: "stroke",
      w: 1.5,
    },
  ],
  "sidebar.workspaceRow.notification": [
    {
      d: "M12 3C8.686 3 6 5.686 6 9L6 13.5L4.5 16.75L19.5 16.75L18 13.5L18 9C18 5.686 15.314 3 12 3Z",
      op: "stroke",
      w: 1.5,
    },
    { d: "M10.25 19.25C10.25 20.216 11.034 21 12 21C12.966 21 13.75 20.216 13.75 19.25", op: "stroke", w: 1.5 },
  ],
};
