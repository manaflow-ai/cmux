import { expect, test } from "bun:test";
import {
  cloudFolderName,
  defaultFolderFor,
  cloudFolders,
  folderRunLocation,
  newChatRunLocation,
  normalizedFolder,
  peerRunLocation,
  runLocationPeer,
  withoutStartPlace,
} from "./runLocationDefault";
import type { AcpmuxSessionEntry } from "./sessionList";

// Expected names computed apart from this code (32-bit FNV-1a over the path's UTF-8 bytes, low 24
// bits), as CloudMoveFolder.remoteName does.
test("a copied folder's name is its own name and the hash of its path", () => {
  expect(cloudFolderName("/Users/me/src/paint")).toBe("paint-33f597");
  expect(cloudFolderName("/Users/me/src")).toBe("src-75be44");
  expect(cloudFolderName("/Users/me/src/café")).toBe("café-717075");
});

test("folders resolve . and .. and drop a trailing slash; relative or escaping ones are none", () => {
  expect(normalizedFolder("/Users/me/src/./paint/")).toBe("/Users/me/src/paint");
  expect(normalizedFolder("/Users/me/x/../src/paint")).toBe("/Users/me/src/paint");
  expect(normalizedFolder("src/paint")).toBeUndefined();
  expect(normalizedFolder("/..")).toBeUndefined();
  expect(normalizedFolder(undefined)).toBeUndefined();
});

test("a folder's places on a machine: the folder or any folder above it as the copy, under each work root", () => {
  const paths = cloudFolders("/Users/me/src/paint");
  expect(paths.has("/home/cmux/work/paint-33f597")).toBe(true);
  expect(paths.has("/root/work/paint-33f597")).toBe(true);
  // The checkout is the folder above: the chat's folder is inside the copy.
  expect(paths.has("/home/cmux/work/src-75be44/paint")).toBe(true);
  expect(paths.has("/home/cmux/work/paint")).toBe(false);
  expect(cloudFolders("/").size).toBe(0);
});

const at = (n: number) => ({ createdAt: n, updatedAt: n });
const local = (cwd: string, n: number): AcpmuxSessionEntry => ({
  sessionId: `l${n}`,
  cwd,
  host: "This Mac",
  hostKind: "local",
  ...at(n),
});
const cloud = (cwd: string, n: number, peer = "cloud-1"): AcpmuxSessionEntry => ({
  sessionId: `c${n}`,
  cwd,
  host: peer,
  hostKind: "cloud",
  peer,
  ...at(n),
});

test("a folder with no chats has no history: the default stays this Mac", () => {
  expect(folderRunLocation("/Users/me/src/paint", [])).toBeUndefined();
  expect(folderRunLocation("/Users/me/src/paint", [local("/Users/me/src/other", 1)])).toBeUndefined();
  expect(folderRunLocation(undefined, [local("/Users/me/src/paint", 1)])).toBeUndefined();
});

test("the folder's newest chat says where: Cloud when it went to a machine from this folder", () => {
  const folder = "/Users/me/src/paint";
  expect(folderRunLocation(folder, [local(folder, 1), cloud("/home/cmux/work/paint-33f597", 2)])).toBe("cloud");
  expect(folderRunLocation(folder, [cloud("/root/work/paint-33f597", 1), local(folder + "/", 2)])).toBe("local");
  // From a folder inside the checkout.
  expect(folderRunLocation(folder, [cloud("/home/cmux/work/src-75be44/paint", 3), local(folder, 2)])).toBe("cloud");
});

test("a Cloud start's copy, under its own chats/<key>/<attempt> place, is this folder's history too", () => {
  const folder = "/Users/me/src/paint";
  const started = "/home/cmux/work/chats/6f1c2a9e-7b1d-4c55-9a0e-2b7f0c1d9e33/a1b2c3d4/paint-33f597";
  expect(withoutStartPlace(started)).toBe("/home/cmux/work/paint-33f597");
  expect(folderRunLocation(folder, [local(folder, 1), cloud(started, 2)])).toBe("cloud");
  // From a folder inside the checkout, under the other work root.
  const inside = "/root/work/chats/k/a1/src-75be44/paint";
  expect(folderRunLocation(folder, [local(folder, 1), cloud(inside, 2)])).toBe("cloud");
  // Another folder's start is not this one's; a short chats/ path is left as it is.
  expect(folderRunLocation(folder, [cloud("/home/cmux/work/chats/k/a1/other-123456", 2)])).toBeUndefined();
  expect(withoutStartPlace("/home/cmux/work/chats/k")).toBe("/home/cmux/work/chats/k");
});

test("another folder's copy, side chats and archived chats are not this folder's history", () => {
  const folder = "/Users/me/src/paint";
  // Same name, another folder's hash.
  expect(folderRunLocation(folder, [local(folder, 1), cloud("/home/cmux/work/paint-000000", 2)])).toBe("local");
  const otherPeerFolder: AcpmuxSessionEntry = {
    sessionId: "s-other",
    cwd: "/Users/me/src/other",
    peer: "gpu-box",
    ...at(5),
  };
  expect(folderRunLocation(folder, [local(folder, 1), otherPeerFolder], { "gpu-box": "ssh" })).toBe("local");
  const side: AcpmuxSessionEntry = { ...cloud("/home/cmux/work/paint-33f597", 9), side: true };
  expect(folderRunLocation(folder, [local(folder, 1), side])).toBe("local");
  const sidePeer: AcpmuxSessionEntry = { sessionId: "sp", cwd: folder, peer: "gpu-box", side: true, ...at(9) };
  expect(folderRunLocation(folder, [local(folder, 1), sidePeer], { "gpu-box": "ssh" })).toBe("local");
  const archived: AcpmuxSessionEntry = { ...cloud("/home/cmux/work/paint-33f597", 9), archived: true };
  expect(folderRunLocation(folder, [local(folder, 1), archived])).toBe("local");
  const archivedPeer: AcpmuxSessionEntry = { sessionId: "ap", cwd: folder, peer: "gpu-box", archived: true, ...at(9) };
  expect(folderRunLocation(folder, [local(folder, 1), archivedPeer], { "gpu-box": "ssh" })).toBe("local");
});

test("an SSH/acpmux peer chat in the folder counts as first-class folder history", () => {
  const folder = "/Users/me/src/paint";
  const ssh = (n: number, peer = "gpu-box"): AcpmuxSessionEntry => ({
    sessionId: `s${n}`,
    cwd: folder,
    peer,
    ...at(n),
  });
  expect(peerRunLocation("gpu-box")).toBe("peer:gpu-box");
  expect(runLocationPeer("peer:gpu-box")).toBe("gpu-box");
  expect(runLocationPeer("local")).toBeUndefined();
  expect(runLocationPeer("cloud")).toBeUndefined();
  expect(runLocationPeer(undefined)).toBeUndefined();
  // Newer SSH peer beats local and Cloud history; peerKinds may mark it "ssh" or omit it.
  expect(folderRunLocation(folder, [local(folder, 1), ssh(5)], { "gpu-box": "ssh" })).toBe("peer:gpu-box");
  expect(folderRunLocation(folder, [cloud("/home/cmux/work/paint-33f597", 2), ssh(5)])).toBe("peer:gpu-box");
  // Newer local or Cloud chat still wins over an older SSH peer chat.
  expect(folderRunLocation(folder, [ssh(2), local(folder, 4)], { "gpu-box": "ssh" })).toBe("local");
  expect(folderRunLocation(folder, [ssh(2), cloud("/home/cmux/work/paint-33f597", 4)], { "gpu-box": "ssh" })).toBe(
    "cloud",
  );
  // Switching between SSH peers follows the newest peer.
  expect(folderRunLocation(folder, [ssh(2, "gpu-box"), ssh(6, "devbox1")], { "gpu-box": "ssh", devbox1: "ssh" })).toBe(
    "peer:devbox1",
  );
  // newChatRunLocation preserves peer defaults unless overridden by Settings Cloud or an explicit pick.
  expect(newChatRunLocation("local", "peer:gpu-box")).toBe("peer:gpu-box");
  expect(newChatRunLocation("cloud", "peer:gpu-box")).toBe("cloud");
  expect(newChatRunLocation("local", "peer:gpu-box", "local")).toBe("local");
});

test("a peer acpmux names a Cloud peer counts as Cloud without a host kind", () => {
  const folder = "/Users/me/src/paint";
  const peerChat: AcpmuxSessionEntry = { sessionId: "p", cwd: "/home/cmux/work/paint-33f597", peer: "vm-7", ...at(4) };
  expect(folderRunLocation(folder, [local(folder, 1), peerChat], { "vm-7": "cloud" })).toBe("cloud");
});

test("Start New Chats In: Cloud makes every new chat Cloud; This Mac leaves the folder's default", () => {
  expect(newChatRunLocation("cloud", undefined)).toBe("cloud");
  expect(newChatRunLocation("cloud", "local")).toBe("cloud");
  expect(newChatRunLocation("local", undefined)).toBeUndefined();
  expect(newChatRunLocation("local", "cloud")).toBe("cloud");
  expect(newChatRunLocation("local", "local")).toBe("local");
});

// cmux#47677: the folder, the place and the model are each their own pick. A folder picked after a new
// chat showed its first one never re-reads the default place, so This Mac stays This Mac.
test("a new chat's default place reads its first folder only; a later folder pick keeps it", () => {
  const first = defaultFolderFor(undefined, "chat-a", "/Users/me/src/paint");
  expect(first).toEqual({ chat: "chat-a", folder: "/Users/me/src/paint" });
  expect(defaultFolderFor(first, "chat-a", "/Users/me/src/other")).toBe(first);
  expect(defaultFolderFor(first, "chat-a", undefined)).toBe(first);
  // Another new chat reads its own first folder.
  expect(defaultFolderFor(first, "chat-b", "/Users/me/src/other")).toEqual({
    chat: "chat-b",
    folder: "/Users/me/src/other",
  });
  // No folder yet: nothing is kept, so the first folder that shows is the one.
  expect(defaultFolderFor(undefined, "chat-a", undefined)).toBeUndefined();
});
