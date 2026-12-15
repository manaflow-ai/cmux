import { createContext } from "react";

/**
 * The search query whose terms Highlight marks: the search results provide it, every other place
 * reads "" and marks nothing. A context, not a prop: a keystroke draws again only the marked texts,
 * not the rows, slots and groups around them (searchRenders.test.tsx). As a prop it drew about 60
 * groups, 50 slots and 24 rows with their menus again on a first letter (WebKit profile, 2026-12-03).
 * A CSS highlight instead of <mark>s drew no text at all, but WebKit checks every range for every
 * text box it paints: a common first letter's 600 ranges took a key 200 to 300 ms in the app.
 *
 * Its own .ts file, not Highlight.tsx's export: a component file that also exports a context loses
 * Fast Refresh (scripts/check-refresh-exports.mjs).
 */
export const SearchMarks = createContext("");
