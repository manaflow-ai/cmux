import { useEffect, useState } from "react";
import { knowledge as api, type KnowledgeItem, type KnowledgeKind } from "../api/features.ts";
import { invalidate, useResource } from "../api/http.ts";
import { Markdown } from "../markdown.tsx";
import { say } from "../mode.ts";
import { Link, navigate } from "../router.tsx";
import { ago, Empty, ErrorNote, Field, Loaded, Page, Section, useAction } from "../ui.tsx";

// Knowledge (documents) and Skills share this page: a list on the left, an editor on the
// right. Enabled items reach every new thread of the team.

const COPY: Record<KnowledgeKind, { title: string; base: string; one: string; description: string; namePh: string; bodyPh: string; descPh: string }> = {
  doc: {
    title: "Knowledge",
    base: "/app/knowledge",
    one: "document",
    description: say("Documents every agent of your team reads at the start of a thread: conventions, architecture notes, how to run things.", "Documents your agents read at the start of a chat: conventions, architecture notes, how to run things."),
    namePh: "Deploy runbook",
    descPh: "When to read this (shown to the agent when the document is long)",
    bodyPh: "Write in Markdown.",
  },
  skill: {
    title: "Skills",
    base: "/app/skills",
    one: "skill",
    description: "Instructions for a kind of task. An agent sees each skill's name and description, and reads the skill before doing that kind of task.",
    namePh: "release-notes",
    descPh: "Use when writing release notes for a tagged version",
    bodyPh: "The steps to follow, in Markdown.",
  },
};

type Draft = { name: string; description: string; body: string; enabled: boolean };
const blank: Draft = { name: "", description: "", body: "", enabled: true };

export default function KnowledgePage({ params }: { params: Record<string, string> }) {
  const kind = (params.kind === "skill" ? "skill" : "doc") as KnowledgeKind;
  const c = COPY[kind];
  const list = useResource(`knowledge.${kind}`, () => api.list(kind));
  const preview = useResource("knowledge.preview", api.preview, 2_000);
  const selected = params.id === "new" ? null : list.data?.items.find((i) => i.id === params.id);
  const editing = params.id === "new" || !!selected;
  const [draft, setDraft] = useState<Draft>(blank);
  const [showPreview, setShowPreview] = useState(false);
  const save = useAction();
  const [confirm, setConfirm] = useState(false);

  useEffect(() => {
    setDraft(selected ? { name: selected.name, description: selected.description, body: selected.body, enabled: selected.enabled } : blank);
    setConfirm(false);
    setShowPreview(false);
    save.clear();
  }, [selected?.id, params.id, kind]);

  const dirty = selected ? draft.name !== selected.name || draft.description !== selected.description || draft.body !== selected.body || draft.enabled !== selected.enabled : !!draft.name.trim();

  async function submit() {
    const r = await save.run<{ item: KnowledgeItem }>(() => (selected ? api.update(selected.id, draft) : api.create({ ...draft, kind })));
    if (!r) return;
    invalidate("knowledge");
    if (!selected) navigate(`${c.base}/${r.item.id}`, { replace: true });
  }

  return (
    <Page
      title={c.title}
      description={c.description}
      wide
      actions={
        <Link className="btn primary" to={`${c.base}/new`}>
          New {c.one}
        </Link>
      }
    >
      <div className="split">
        <div className="split-list">
          <Loaded r={list} what={c.title}>
            {(d) =>
              d.items.length ? (
                <div className="table">
                  {d.items.map((i) => (
                    <Link key={i.id} to={`${c.base}/${i.id}`} className={`table-row${i.id === params.id ? " on" : ""}`}>
                      <span className={`status ${i.enabled ? "ok" : "idle"}`} title={i.enabled ? say("Given to new threads", "Given to new chats") : "Off"}>
                        <i className="dot" />
                      </span>
                      <span className="grow ellipsis">{i.name}</span>
                      <span className="muted small">{ago(i.updatedAt)}</span>
                    </Link>
                  ))}
                </div>
              ) : (
                <Empty title={`No ${c.one}s yet`}>
                  <Link to={`${c.base}/new`}>Write the first one.</Link>
                </Empty>
              )
            }
          </Loaded>
        </div>
        <div className="split-main">
          {editing ? (
            <form
              className="form"
              onSubmit={(e) => {
                e.preventDefault();
                void submit();
              }}
            >
              <Field label="Name" hint={selected ? `On a machine: ~/knowledge/${kind === "skill" ? `skills/${selected.slug}/SKILL.md` : `${selected.slug}.md`}` : undefined}>
                <input className="input" required autoFocus={!selected} value={draft.name} placeholder={c.namePh} onChange={(e) => setDraft({ ...draft, name: e.target.value })} />
              </Field>
              <Field label="Description">
                <input className="input" value={draft.description} placeholder={c.descPh} onChange={(e) => setDraft({ ...draft, description: e.target.value })} />
              </Field>
              <div className="field">
                <div className="field-label row-gap">
                  <span className="grow">Content</span>
                  <button type="button" className="btn ghost sm" onClick={() => setShowPreview((v) => !v)}>
                    {showPreview ? "Edit" : "Preview"}
                  </button>
                </div>
                {showPreview ? (
                  <div className="panel pad">
                    <Markdown text={draft.body || "_Nothing written yet._"} />
                  </div>
                ) : (
                  <textarea className="input mono" rows={16} value={draft.body} placeholder={c.bodyPh} onChange={(e) => setDraft({ ...draft, body: e.target.value })} />
                )}
              </div>
              <label className="check">
                <input type="checkbox" checked={draft.enabled} onChange={(e) => setDraft({ ...draft, enabled: e.target.checked })} />
                {say("Give to new threads", "Give to new chats")}
              </label>
              <ErrorNote>{save.error}</ErrorNote>
              <div className="row-gap">
                <button type="submit" className="btn primary" disabled={save.pending || !dirty || !draft.name.trim()}>
                  {selected ? "Save" : `Create ${c.one}`}
                </button>
                {selected &&
                  (confirm ? (
                    <>
                      <button
                        type="button"
                        className="btn danger"
                        onClick={async () => {
                          if (await save.run(() => api.remove(selected.id))) {
                            invalidate("knowledge");
                            navigate(c.base, { replace: true });
                          }
                        }}
                      >
                        Delete this {c.one}
                      </button>
                      <button type="button" className="btn ghost" onClick={() => setConfirm(false)}>
                        Keep
                      </button>
                    </>
                  ) : (
                    <button type="button" className="btn ghost" onClick={() => setConfirm(true)}>
                      Delete
                    </button>
                  ))}
              </div>
            </form>
          ) : (
            <Section title={say("What a new thread receives", "What a new chat receives")} description={say("This text goes in front of the first message of every new thread, and the files are written to the machine.", "This text goes in front of the first message of every new chat, and the files are written to the machine.")}>
              {preview.data?.context ? (
                <>
                  <pre className="panel pad pre-wrap">{preview.data.context}</pre>
                  <div className="muted small">Files: {preview.data.files.map((f) => `~/${f}`).join(", ")}</div>
                </>
              ) : (
                <div className="muted small">{preview.data ? say("Nothing is enabled, so new threads start without team knowledge.", "Nothing is on, so new chats start without it.") : ""}</div>
              )}
            </Section>
          )}
        </div>
      </div>
    </Page>
  );
}
