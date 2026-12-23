import { createContext } from "react";

/// Where the editor of a reply (IncomingMessageCard.tsx) is drawn when that is not under its message: laid over the app's
/// transcript (metalRows/AppEdit.tsx).
export const ReplyPlaceContext = createContext<HTMLElement | undefined>(undefined);
