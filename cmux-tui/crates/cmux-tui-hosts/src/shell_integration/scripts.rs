//! Zstd-packed shell integration scripts (`cmux-embed`), inflated on demand when
//! materializing scripts to disk or checking incognito hooks.

use cmux_embed::{PackedStr, packed_str};

pub(super) struct Script {
    pub(super) path: &'static str,
    parts: &'static [&'static PackedStr],
}

impl Script {
    pub(super) fn inflate(&self) -> String {
        let cap: usize = self.parts.iter().map(|part| part.len()).sum();
        let mut out = String::with_capacity(cap);
        for part in self.parts {
            out.push_str(&part.inflate());
        }
        out
    }
}

static ZSH_ZSHENV: PackedStr =
    packed_str!(include_str!("../../../../../ghostty-next/src/shell-integration/zsh/.zshenv"));
static ZSH_GHOSTTY_INTEGRATION: PackedStr = packed_str!(include_str!(
    "../../../../../ghostty-next/src/shell-integration/zsh/ghostty-integration"
));
static ZSH_AGENT_SHIMS: PackedStr =
    packed_str!(include_str!("../../../../../Resources/cmux-cli-path/zsh/agent-shims.zsh"));
static ZSH_SHELL_STATE: PackedStr = packed_str!(include_str!("shell-state.zsh"));
static ZSH_INCOGNITO_HISTORY: PackedStr = packed_str!(include_str!("incognito-history.zsh"));
static ZSH_OMZ_UPDATE: PackedStr =
    packed_str!(include_str!("../../../../../Resources/cmux-cli-path/zsh/omz-update.zsh"));

static BASH_GHOSTTY: PackedStr = packed_str!(include_str!(
    "../../../../../ghostty-next/src/shell-integration/bash/ghostty.bash"
));
static BASH_AGENT_SHIMS: PackedStr =
    packed_str!(include_str!("../../../../../Resources/cmux-cli-path/bash/agent-shims.bash"));
static BASH_SHELL_STATE: PackedStr = packed_str!(include_str!("shell-state.bash"));
static BASH_INCOGNITO_HISTORY: PackedStr = packed_str!(include_str!("incognito-history.bash"));
static BASH_PREEXEC: PackedStr = packed_str!(include_str!(
    "../../../../../ghostty-next/src/shell-integration/bash/bash-preexec.sh"
));

static FISH_GHOSTTY: PackedStr = packed_str!(include_str!(
    "../../../../../ghostty-next/src/shell-integration/fish/vendor_conf.d/ghostty-shell-integration.fish"
));
static FISH_AGENT_SHIMS: PackedStr =
    packed_str!(include_str!("../../../../../Resources/cmux-cli-path/fish/agent-shims.fish"));
static FISH_INCOGNITO_HISTORY: PackedStr =
    packed_str!(include_str!("cmux-tui-incognito-history.fish"));
static NVIM_PROGRAM_RESUME: PackedStr =
    packed_str!(include_str!("../../../cmux-tui-core/src/program_resume/nvim-program-resume.lua"));

/// The app's cmux-cli-path startup files that run the incognito history
/// hook, as the app bundle ships them (`BundledCLIEnvironment`).
pub(super) static APP_ZSHENV: PackedStr =
    packed_str!(include_str!("../../../../../Resources/cmux-cli-path/zsh/.zshenv"));
pub(super) static APP_FISH: PackedStr = packed_str!(include_str!(
    "../../../../../Resources/cmux-cli-path/fish/vendor_conf.d/cmux-cli-path.fish"
));

pub(super) const SCRIPTS: &[Script] = &[
    Script { path: "zsh/.zshenv", parts: &[&ZSH_ZSHENV] },
    // The cmux-tui additions run after the user's startup files: zsh's
    // integration body runs from `.zshenv` and registers a precmd hook, and
    // the bash script sources the startup files before its own setup.
    Script {
        path: "zsh/ghostty-integration",
        parts: &[
            &ZSH_GHOSTTY_INTEGRATION,
            &ZSH_AGENT_SHIMS,
            &ZSH_SHELL_STATE,
            &ZSH_INCOGNITO_HISTORY,
            &ZSH_OMZ_UPDATE,
        ],
    },
    Script {
        path: "bash/ghostty.bash",
        parts: &[&BASH_GHOSTTY, &BASH_AGENT_SHIMS, &BASH_SHELL_STATE, &BASH_INCOGNITO_HISTORY],
    },
    Script { path: "bash/bash-preexec.sh", parts: &[&BASH_PREEXEC] },
    Script { path: "fish/vendor_conf.d/ghostty-shell-integration.fish", parts: &[&FISH_GHOSTTY] },
    // Ghostty's fish script ends with `exit`, so the cmux-tui addition is its
    // own vendor file; fish reads every `vendor_conf.d` file at startup.
    Script { path: "fish/vendor_conf.d/cmux-tui-agent-shims.fish", parts: &[&FISH_AGENT_SHIMS] },
    Script {
        path: "fish/vendor_conf.d/cmux-tui-incognito-history.fish",
        parts: &[&FISH_INCOGNITO_HISTORY],
    },
    // Neovim's half of OSC 7577 (docs/program-resume.md, "Neovim"): every
    // `nvim` started from an integrated shell loads it from
    // `XDG_DATA_DIRS/nvim/site/plugin` (`NVIM_DATA_DIR`).
    Script {
        path: "share/nvim/site/plugin/cmux-program-resume.lua",
        parts: &[&NVIM_PROGRAM_RESUME],
    },
];

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn packed_shell_integration_scripts_inflate_and_save_bytes() {
        let all: [&PackedStr; 17] = [
            &ZSH_ZSHENV,
            &ZSH_GHOSTTY_INTEGRATION,
            &ZSH_AGENT_SHIMS,
            &ZSH_SHELL_STATE,
            &ZSH_INCOGNITO_HISTORY,
            &ZSH_OMZ_UPDATE,
            &BASH_GHOSTTY,
            &BASH_AGENT_SHIMS,
            &BASH_SHELL_STATE,
            &BASH_INCOGNITO_HISTORY,
            &BASH_PREEXEC,
            &FISH_GHOSTTY,
            &FISH_AGENT_SHIMS,
            &FISH_INCOGNITO_HISTORY,
            &NVIM_PROGRAM_RESUME,
            &APP_ZSHENV,
            &APP_FISH,
        ];
        let raw_total: usize = all.iter().map(|s| s.len()).sum();
        let packed_total: usize = all.iter().map(|s| s.packed_len()).sum();
        eprintln!(
            "shell_integration packed: {raw_total} -> {packed_total} B (save {} B/arch)",
            raw_total - packed_total
        );
        assert!(packed_total * 2 < raw_total, "expected >50% compression");
        for script in SCRIPTS {
            assert!(!script.inflate().is_empty(), "empty script {}", script.path);
        }
        assert!(!APP_ZSHENV.inflate().is_empty());
        assert!(!APP_FISH.inflate().is_empty());
    }
}
