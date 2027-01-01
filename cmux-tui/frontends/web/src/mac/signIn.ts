// The page before the page: scripts/signIn.mjs serves it until this browser has a cmux sign-in.
import { locale } from "../i18n";
import "./signIn.css";
import { m, type MacText } from "./strings";

const root = document.getElementById("sign-in")!;
document.documentElement.lang = locale();

const title = document.createElement("h1");
title.textContent = "cmux";
const text = document.createElement("p");
text.setAttribute("role", "status");
const form = document.createElement("form");
const code = document.createElement("input");
code.name = "code";
code.autocomplete = "one-time-code";
code.autocapitalize = "none";
code.spellcheck = false;
code.maxLength = 16;
code.setAttribute("aria-label", m("signInCode"));
code.placeholder = m("signInCode");
const go = document.createElement("button");
go.textContent = m("signInGo");
form.append(code, go);
const send = document.createElement("button");
send.type = "button";
root.append(title, text, form, send);

const ask = async (path: string, body?: string): Promise<string> => {
  try {
    const response = await fetch(path, {
      method: body === undefined && path.endsWith("/state") ? "GET" : "POST",
      body,
    });
    return ((await response.json()) as { state: string }).state;
  } catch {
    return "failed";
  }
};

function show(message: MacText, typing: boolean) {
  text.textContent = m(message);
  form.hidden = !typing;
  send.textContent = m(typing ? "signInAgain" : "signIn");
  send.className = typing ? "quiet" : "";
  send.disabled = go.disabled = false;
  if (typing) code.focus();
}

send.onclick = async () => {
  send.disabled = go.disabled = true;
  text.textContent = m("connecting");
  const state = await ask("/sign-in/start");
  code.value = "";
  if (state === "code") show("signInConfirm", true);
  else show(state === "busy" ? "signInBusy" : "signInFailed", false);
};
form.onsubmit = async (event) => {
  event.preventDefault();
  if (!code.value.trim()) return;
  send.disabled = go.disabled = true;
  const state = await ask("/sign-in/finish", code.value.trim());
  if (state === "done") return location.replace("/");
  code.select();
  if (state === "ended") show("signInEnded", false);
  else show(state === "wrong" ? "signInWrong" : "signInFailed", true);
};

show("signInBody", false);
// A phone may load this page again on the way back from its mail app. The code still works then.
void ask("/sign-in/state").then((state) => {
  if (state === "done") location.replace("/");
  else if (state === "code" && !send.disabled) show("signInConfirm", true);
});
