import { createContext, useContext, useEffect, useState } from "react";
import { projectLabel } from "./sessionList";

export type ReadPeerFolders = (peer: string) => Promise<unknown>;
export const PeerFolderReader = createContext<ReadPeerFolders | undefined>(undefined);

type Answer = {
  peer: string;
  read: ReadPeerFolders;
  folders?: { id: string; label: string; detail: string }[];
};

/// Read once per open. A late answer from an old connection or another machine must never
/// populate this machine's picker. An unsupported peer still accepts an explicit absolute path.
export function usePeerStartFolders(peer: string | undefined) {
  const read = useContext(PeerFolderReader);
  const [answer, setAnswer] = useState<Answer>();
  useEffect(() => {
    setAnswer(undefined);
    if (!read || !peer) return;
    let active = true;
    void read(peer).then(
      (value) => {
        if (!active) return;
        const paths = (value as { folders?: unknown } | null)?.folders;
        if (!Array.isArray(paths)) return setAnswer({ peer, read });
        const folders = paths
          .filter(
            (path): path is string =>
              typeof path === "string" && path.startsWith("/") && path !== "/" && !path.includes("\0"),
          )
          .map((id) => ({ id, label: projectLabel(id), detail: id }));
        setAnswer({ peer, read, folders });
      },
      () => {
        if (active) setAnswer({ peer, read });
      },
    );
    return () => {
      active = false;
    };
  }, [peer, read]);
  const current = answer && answer.peer === peer && answer.read === read ? answer : undefined;
  return { folders: current?.folders, loading: !!peer && !!read && !current };
}
