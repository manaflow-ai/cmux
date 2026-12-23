// The pictures a call's row draws, told to a reader of that row: the rows of the app's Metal transcript
// (metalRows/CapturedRow.tsx), which draw them themselves. Nobody reads them anywhere else.
import { createContext } from "react";

export type DrawnPictures = { sources: readonly string[]; label: string };

/** Takes the pictures of each line drawn under it, by the line's wrapper. They are drawn nowhere then. */
export type TakePictures = (host: Element, drawn: DrawnPictures) => void;

export const PictureReads = createContext<TakePictures | undefined>(undefined);
