// The React commit hook, in place before react-dom loads (renderCounts.ts says why). main.tsx imports
// this first; ES modules run in import order, so react-dom (imported later, through mountModel) finds it.
import { installRenderHook } from "./renderCounts";

installRenderHook();
