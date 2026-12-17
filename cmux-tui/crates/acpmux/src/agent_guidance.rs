//! cmux's built-in guidance for the agents it runs, and the person's own skills.
//!
//! Leo, 2026-11-05, on the Claude Code desktop app's task list, session cards, session links
//! and wrap-up box: "presumably specifically in the claude code desktop there are a few
//! skills/system prompts that let you guys know about them... cmux-next should add a few and
//! we can think about extending them as well and letting other users define stuff too!"
//! Design: plans/cmux-next/agent-guidance-DESIGN.md.
//!
//! Each harness gets it through its own mechanism:
//! - Claude Code: the `cmux:cmux-chat` skill in the session plugin (`agent_tools::SKILL_FILES`;
//!   only its description reaches the prompt) plus [`CLAUDE_GUIDANCE`], the cmux rules, in its
//!   system prompt (`--append-system-prompt`, `context_inventory::launch_args`). The person's
//!   skills are a second session plugin, `cmux-user` ([`materialize_user_plugin`]), so Claude
//!   Code lists them natively.
//! - Codex and every other harness: [`AGENT_GUIDANCE`], as Codex's developer instructions
//!   (`-c developer_instructions`) or else in the first-turn context, and an index of cmux's own
//!   skills whose tools the chat has (`agent_tools::skill_index`) and of the person's skills
//!   (name, description, path) so the agent reads one when it applies.
//!
//! The text is captured when the session is created (`context_inventory::snapshot_session`),
//! so the Context viewer shows exactly what the chat got. Switches, all on by default, are
//! settings keys (schemas/settings/source/agent-guidance.json):
//! `agents.guidance.claude`, `agents.guidance.codex`, `agents.guidance.otherAgents` and
//! `agents.guidance.userSkills`.

use std::path::{Path, PathBuf};

use serde_json::{Value, json};

/// The second Claude Code plugin, holding the person's skills (`cmux-user:<name>`).
pub const USER_PLUGIN_NAME: &str = "cmux-user";
/// Overrides the folder of the person's skills (tests, and a person who keeps them elsewhere).
pub const USER_SKILLS_DIR_ENV: &str = "CMUX_AGENT_SKILLS_DIR";

/// At most this many of the person's skills reach a session (a name order cut).
const MAX_USER_SKILLS: usize = 64;
/// At most this many files, and bytes per file, are copied from one skill's folder.
const MAX_FILES_PER_SKILL: usize = 200;
const MAX_FILE_BYTES: u64 = 1024 * 1024;
/// At most this many bytes in all are copied into the plugin (files past it are left out, logged).
const MAX_PLUGIN_BYTES: u64 = 32 * 1024 * 1024;
/// A skill folder deeper than this is not walked further.
const MAX_DEPTH: usize = 4;
/// A skill's description in the first-turn index is cut to this many characters.
const MAX_DESCRIPTION_CHARS: usize = 300;

/// Claude Code's first-turn guidance: the cmux-specific rules themselves, with the
/// `cmux:cmux-chat` skill for the rest. It carries the rules instead of pointing at the skill
/// because the pointer did not work: with a person's own skills, Claude Code's listing budget
/// cut `cmux:cmux-chat` to its bare name (5 tokens, Claude Code's own context report), and in
/// 16 NEXT chats that had the pointer, none loaded the skill and one kept a TodoWrite list
/// (2026-11-09 audit, cmuxterm-hq docs/agent-context-audit.md). Long work goes to the
/// background so the person always gets an answer (Leo, 2026-11-06: "either there's some sort
/// of prompt or a skill that tells you to do that, or we just do it for you"; acpmux also
/// moves it, `hub/auto_background.rs`).
pub const CLAUDE_GUIDANCE: &str = "cmux NEXT draws your work in this chat (defaults; the person's own instructions win):
- Run research, reviews, waits and subagents in the background; keep answering meanwhile. Fork helpers by default (Agent subagent_type: fork); inside a fork, start a fresh helper (subagent_type lean or claude) with a self-contained brief.
- Name another session as HOST/NAME or cmux://agent/<harness>/<sessionId> in inline code (a chip); never invent an id.
- Skip the recap for short answers or plain conversation. After changes or multi-step work, recap what changed, what you verified and what remains. Use acpmux_wrap_up for decisions when listed.
- UI work: load cmux:cmux-ui-preview before the first UI edit (live mode, a preview tab, before/after pictures).
- Sub-sessions, offered sessions, editing cmux: load cmux:cmux-chat with your first reads.";

/// Every other harness's first-turn guidance.
pub const AGENT_GUIDANCE: &str = "cmux chat guidance: cmux NEXT draws your work in this chat (defaults; the person's own instructions win):
- Side sessions (only with the tools listed; skip this when they are not): start one (cmux.subsessions_start_session, worktree: true if it edits files yours may touch) only when the person asked for parallel or background work, with the assignment and expected result (and background, in a separate worktree). Work you noticed outside the task: offer it (cmux.sessions_offer_session mid-turn, cmux.sessions_suggest_tasks at turn end), not do it here. Never a session for a quick lookup or an answer you need now.
- Run research, reviews, waits and subagents in the background; keep answering meanwhile. Fork helpers with inherited turns by default; a forked helper that needs more help starts a fresh one with a self-contained brief.
- Name another session as HOST/NAME or cmux://agent/<harness>/<sessionId> in inline code (a link); never invent an id.
- Skip the recap for short answers or plain conversation. After changes or multi-step work, recap what changed, what you verified and what remains. Use acpmux_wrap_up for decisions when listed.
- UI work: read the cmux-ui-preview skill before the first UI edit (live mode, a preview tab, 1:1 interactive cards, before/after shots/clips, trying it at turn end).
- Editing cmux itself: the cmux-live and cmux-customization guides (`cmux docs search live`).";

/// The harness families the switches name.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Family {
    Claude,
    Codex,
    Other,
}

impl Family {
    /// From a profile's family (`config::derive_family`), e.g. `claude`, `codex`, `gemini`.
    pub fn of(family: &str) -> Self {
        if family.starts_with("claude") {
            Family::Claude
        } else if family.starts_with("codex") {
            Family::Codex
        } else {
            Family::Other
        }
    }
}

/// The settings switches, read when a session is created.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Switches {
    pub claude: bool,
    pub codex: bool,
    pub other: bool,
    pub user_skills: bool,
}

impl Default for Switches {
    fn default() -> Self {
        Switches { claude: false, codex: false, other: false, user_skills: true }
    }
}

impl Switches {
    /// From the settings file's text. Built-in guidance switches default off unless explicitly
    /// enabled; `userSkills` defaults on so the person's own skills reach new chats.
    pub fn from_settings_text(text: Option<&str>) -> Self {
        let doc = text.and_then(crate::user_settings::document);
        let flag = |key: &str, default: bool| match doc
            .as_ref()
            .and_then(|d| crate::user_settings::value(d, key))
        {
            Some(Value::Bool(b)) => b,
            _ => default,
        };
        Switches {
            claude: flag("agents.guidance.claude", false),
            codex: flag("agents.guidance.codex", false),
            other: flag("agents.guidance.otherAgents", false),
            user_skills: flag("agents.guidance.userSkills", true),
        }
    }

    pub fn current() -> Self {
        Self::from_settings_text(crate::user_settings::text().as_deref())
    }

    pub fn builtin_for(&self, family: Family) -> bool {
        match family {
            Family::Claude => self.claude,
            Family::Codex => self.codex,
            Family::Other => self.other,
        }
    }
}

/// One of the person's skills: `<dir>/SKILL.md` with `name` and `description` frontmatter.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct UserSkill {
    pub name: String,
    pub description: String,
    pub dir: PathBuf,
}

/// `$CMUX_AGENT_SKILLS_DIR`, else `$XDG_CONFIG_HOME/cmux/skills`, else `~/.config/cmux/skills`
/// (`cmux-next` instead of `cmux` on macOS, `cmux_config::NEXT_DIR`).
pub fn user_skills_dir() -> Option<PathBuf> {
    let var = |name: &str| std::env::var_os(name).filter(|v| !v.is_empty()).map(PathBuf::from);
    if let Some(dir) = var(USER_SKILLS_DIR_ENV) {
        return Some(dir);
    }
    if let Some(xdg) = var("XDG_CONFIG_HOME") {
        return Some(xdg.join(cmux_config::NEXT_DIR).join("skills"));
    }
    var("HOME")
        .or_else(dirs::home_dir)
        .map(|home| home.join(".config").join(cmux_config::NEXT_DIR).join("skills"))
}

/// The person's skills in `dir`, in name order. A folder without a readable `SKILL.md`, or one
/// whose frontmatter lacks a valid `name` or a `description`, is skipped (and logged).
pub fn user_skills(dir: &Path) -> Vec<UserSkill> {
    let Ok(entries) = std::fs::read_dir(dir) else { return Vec::new() };
    let mut skills: Vec<UserSkill> = entries
        .flatten()
        .filter(|e| e.file_type().is_ok_and(|t| t.is_dir()))
        .filter_map(|e| {
            let skill_dir = e.path();
            let file = skill_dir.join("SKILL.md");
            // `symlink_metadata`: a symlinked SKILL.md is refused, so the index never points an
            // agent outside the skills folder.
            if std::fs::symlink_metadata(&file)
                .map_or(true, |m| !m.file_type().is_file() || m.len() > MAX_FILE_BYTES)
            {
                return None;
            }
            let text = std::fs::read_to_string(&file).ok()?;
            match frontmatter(&text) {
                Some((name, description)) if valid_name(&name) => {
                    let description = cap_description(&description);
                    Some(UserSkill { name, description, dir: skill_dir })
                }
                _ => {
                    tracing::warn!(
                        "agent guidance: {} has no valid name and description frontmatter",
                        file.display()
                    );
                    None
                }
            }
        })
        .collect();
    skills.sort_by(|a, b| a.name.cmp(&b.name));
    skills.dedup_by(|a, b| a.name == b.name);
    skills.truncate(MAX_USER_SKILLS);
    skills
}

/// `description` cut to `MAX_DESCRIPTION_CHARS`, with an ellipsis when cut.
fn cap_description(description: &str) -> String {
    let mut chars = description.chars();
    let head: String = chars.by_ref().take(MAX_DESCRIPTION_CHARS).collect();
    if chars.next().is_some() { format!("{head}…") } else { head }
}

/// A skill name Claude Code accepts: lowercase letters, digits and `-`, at most 64.
fn valid_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 64
        && name.chars().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-')
}

/// `name` and `description` from a `---` frontmatter block, read as YAML (a `description: >-`
/// block scalar included), the one reader `cmux agent-config skills` uses too.
pub(crate) fn frontmatter(text: &str) -> Option<(String, String)> {
    cmux_agent_customize::frontmatter::name_and_description(text)
}

/// The first-turn guidance for a session of `family`, or `None` when nothing is on.
/// Claude Code gets the person's skills as a plugin, so only other harnesses get the index.
pub fn first_turn_text(
    family: Family,
    switches: &Switches,
    skills: &[UserSkill],
) -> Option<String> {
    let mut out = String::new();
    if switches.builtin_for(family) {
        out.push_str(if family == Family::Claude { CLAUDE_GUIDANCE } else { AGENT_GUIDANCE });
    }
    if switches.user_skills && family != Family::Claude && !skills.is_empty() {
        if !out.is_empty() {
            out.push_str("\n\n");
        }
        out.push_str(
            "The person's own skills (cmux user skills). When one's description matches the task, read its SKILL.md first and follow it:",
        );
        for skill in skills {
            let file = skill.dir.join("SKILL.md");
            out.push_str(&format!(
                "\n- {}: {} ({})",
                skill.name,
                skill.description,
                file.display()
            ));
        }
    }
    (!out.is_empty()).then_some(out)
}

/// The guidance for a new session of profile `harness`, read now. `remote_origin`: a session
/// started for a remote client, which gets no cmux tools and so no cmux skills.
pub fn for_session(
    cfg: &crate::config::Config,
    harness: &str,
    remote_origin: bool,
) -> Option<String> {
    // Antigravity (`agy`) discovers skills natively (`~/.agents/skills`, `.agents/skills`) and has
    // its own subagent/workflow loop (`invoke_subagent`, `run_workflow`); cmux generic guidance
    // steers it away from base behavior and duplicates its skill index.
    if crate::context_inventory::family_for_folder(cfg, harness) == "antigravity" {
        return None;
    }
    let family = Family::of(&cfg.family(harness).unwrap_or_else(|| harness.to_owned()));
    let switches = Switches::current();
    let skills = if switches.user_skills {
        user_skills_dir().map(|d| user_skills(&d)).unwrap_or_default()
    } else {
        Vec::new()
    };
    // Claude Code lists cmux's skills from the session plugin; the built-in switch for the
    // family turns this index off with the rest of cmux's guidance.
    let cmux_skills = if family != Family::Claude && switches.builtin_for(family) {
        let env = cfg.harnesses.get(harness).map(|p| p.env.clone()).unwrap_or_default();
        crate::agent_tools::skill_index::for_new_session(remote_origin, &env)
    } else {
        Vec::new()
    };
    let text = first_turn_text(family, &switches, &skills);
    match cmux_skills_text(&cmux_skills) {
        Some(index) => Some(match text {
            Some(text) => format!("{text}\n\n{index}"),
            None => index,
        }),
        None => text,
    }
}

/// cmux's own skills for a harness without Claude Code's plugin, or `None` without any. Their
/// folders share one parent (the session plugin's `skills/`), so it is written once.
pub fn cmux_skills_text(skills: &[UserSkill]) -> Option<String> {
    let parent = skills.first()?.dir.parent()?;
    let shared = skills.iter().all(|s| s.dir.parent() == Some(parent));
    let mut out = if shared {
        format!(
            "cmux skills, each at {}/<name>/SKILL.md. When one's description matches the task, read its SKILL.md first and follow it:",
            parent.display()
        )
    } else {
        "cmux skills. When one's description matches the task, read its SKILL.md first and follow it:"
            .to_owned()
    };
    for skill in skills {
        out.push_str(&format!("\n- {}: {}", skill.name, skill.description));
        if !shared {
            out.push_str(&format!(" ({})", skill.dir.join("SKILL.md").display()));
        }
    }
    Some(out)
}

/// The person's skills as a Claude Code plugin under `state_dir`, written once per content hash
/// (to a temporary folder, then renamed). `None` with no skills. Only regular files are copied,
/// never a symlink's target, so a skill cannot pull in files from outside its folder.
pub fn materialize_user_plugin(
    state_dir: &Path,
    skills: &[UserSkill],
) -> anyhow::Result<Option<PathBuf>> {
    materialize_within(state_dir, skills, MAX_PLUGIN_BYTES)
}

/// [`materialize_user_plugin`] copying at most `budget` bytes of skill files in all, so a huge
/// skills folder cannot fill memory or the state volume. Each skill's SKILL.md goes first.
fn materialize_within(
    state_dir: &Path,
    skills: &[UserSkill],
    budget: u64,
) -> anyhow::Result<Option<PathBuf>> {
    if skills.is_empty() {
        return Ok(None);
    }
    let mut files: Vec<(String, Vec<u8>)> = Vec::new();
    let mut total: u64 = 0;
    let mut left_out = 0usize;
    for skill in skills {
        let mut found = Vec::new();
        collect_files(&skill.dir, Path::new(""), 0, &mut found);
        found.sort_by_key(|rel| (rel != Path::new("SKILL.md"), rel.clone()));
        for rel in found.into_iter().take(MAX_FILES_PER_SKILL) {
            let path = skill.dir.join(&rel);
            let Ok(len) = std::fs::symlink_metadata(&path).map(|m| m.len()) else { continue };
            if total.saturating_add(len) > budget {
                left_out = left_out.saturating_add(1);
                continue;
            }
            if let Ok(bytes) = std::fs::read(&path) {
                total = total.saturating_add(bytes.len() as u64);
                files.push((format!("skills/{}/{}", skill.name, rel.to_string_lossy()), bytes));
            }
        }
    }
    if left_out > 0 {
        tracing::warn!(
            "agent guidance: {left_out} skill file(s) left out of the plugin: over {budget} bytes in all"
        );
    }
    let manifest = json!({
        "name": USER_PLUGIN_NAME,
        "description": format!(
            "Your own skills from ~/.config/{}/skills, for agents cmux starts",
            cmux_config::NEXT_DIR
        ),
        "version": env!("CARGO_PKG_VERSION"),
    });
    files.push((".claude-plugin/plugin.json".to_owned(), manifest.to_string().into_bytes()));
    let mut all = Vec::new();
    for (path, bytes) in &files {
        all.extend_from_slice(path.as_bytes());
        all.push(0);
        all.extend_from_slice(bytes);
        all.push(0);
    }
    let hash = crate::sha256::sha256_hex(&all);
    let dir = state_dir.join(format!("user-{}", hash.get(..16).unwrap_or(&hash)));
    if dir.join(".claude-plugin/plugin.json").is_file() {
        return Ok(Some(dir));
    }
    // Written through the folder this daemon holds (`home_fs`): a home replaced after the check
    // never gets the plugin.
    crate::config::refuse_lost_home(state_dir)?;
    crate::home_fs::create_dir_all(state_dir, 0o777)?;
    let tmp = state_dir.join(format!(".tmp-user-{}", uuid::Uuid::now_v7()));
    let write = || -> anyhow::Result<()> {
        for (path, bytes) in &files {
            let file = tmp.join(path);
            if let Some(parent) = file.parent() {
                crate::home_fs::create_dir_all(parent, 0o777)?;
            }
            crate::home_fs::write_synced(&file, bytes)?;
        }
        Ok(())
    };
    if let Err(e) = write() {
        let _ = crate::home_fs::remove_dir_all(&tmp);
        return Err(e);
    }
    match crate::home_fs::rename(&tmp, &dir) {
        Ok(()) => Ok(Some(dir)),
        Err(_) if dir.join(".claude-plugin/plugin.json").is_file() => {
            let _ = crate::home_fs::remove_dir_all(&tmp);
            Ok(Some(dir))
        }
        Err(e) => {
            let _ = crate::home_fs::remove_dir_all(&tmp);
            Err(e.into())
        }
    }
}

/// Regular files under `root/rel`, as paths relative to `root`; hidden entries and symlinks skipped.
fn collect_files(root: &Path, rel: &Path, depth: usize, out: &mut Vec<PathBuf>) {
    if depth > MAX_DEPTH || out.len() >= MAX_FILES_PER_SKILL {
        return;
    }
    let Ok(entries) = std::fs::read_dir(root.join(rel)) else { return };
    for entry in entries.flatten() {
        let name = entry.file_name();
        if name.to_string_lossy().starts_with('.') {
            continue;
        }
        let Ok(kind) = entry.file_type() else { continue };
        let child = rel.join(&name);
        if kind.is_dir() {
            collect_files(root, &child, depth + 1, out);
        } else if kind.is_file() && entry.metadata().is_ok_and(|m| m.len() <= MAX_FILE_BYTES) {
            out.push(child);
        }
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "agent_guidance_tests.rs"]
mod tests;
