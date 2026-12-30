/// The folder a machine pick starts a new chat in.
///
/// Picking a machine in a new chat's composer used to prefill the first folder any chat of the person's
/// ran in there. Another machine checks the folder of a chat started from this Mac: a remote Claude chat
/// must run in a git checkout (or its own scratch folder), since Claude leaves empty placeholder files in
/// its working folder (acpmux hub/remote_cwd.rs, `remote.cwd_not_checkout`). A folder that only holds
/// checkouts was prefilled all the same, the machine refused the start, and the chat ran on this Mac.
/// So a pick of another machine prefills only a folder known to be a checkout there, else no folder
/// (the machine makes the chat its own folder). The folder menu still lists every known folder.

/// What a chat row says of its folder (model.ts session entry; acpmux names the branch `gitBranch`).
export type FolderChat = { cwd?: string; branch?: string; gitBranch?: string; worktree?: string };

function sameFolder(left: string | undefined, right: string): boolean {
  return left !== undefined && left.replace(/\/+$/, "") === right.replace(/\/+$/, "");
}

/// Whether `folder` is known to be a git checkout: a chat that ran in it reports a branch or a worktree.
export function knownCheckout(folder: string, chats: readonly FolderChat[]): boolean {
  return chats.some((chat) => sameFolder(chat.cwd, folder) && Boolean(chat.branch || chat.gitBranch || chat.worktree));
}

/// The folder a pick of a machine starts in, of `folders` (its known ones, the likeliest first).
/// `checksFolder`: the machine refuses a folder that is no checkout (another machine over SSH); then only
/// a known checkout is taken, and none known means no folder. This Mac and Cloud take the first, as before.
export function machineStartFolder(
  folders: readonly string[],
  chats: readonly FolderChat[],
  checksFolder: boolean,
): string | undefined {
  if (!checksFolder) return folders[0];
  return folders.find((folder) => knownCheckout(folder, chats));
}
