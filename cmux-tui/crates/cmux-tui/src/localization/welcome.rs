//! `welcome` strings of the CLI catalog (English and Japanese): the banner,
//! headings, footer hints, usage, and usage errors of `cmux welcome`
//! (`cli/welcome.rs`).

#[derive(Debug, PartialEq, Eq)]
pub(crate) struct WelcomeMessages {
    /// `cmux welcome --help`.
    pub usage: &'static str,
    /// An unexpected argument or flag; `{arg}` is that word.
    pub unknown_arg: &'static str,
    /// First tagline line beside the logo.
    pub tagline_1: &'static str,
    /// Second tagline line beside the logo.
    pub tagline_2: &'static str,
    /// Heading above the default shortcuts list.
    pub shortcuts_heading: &'static str,
    /// Label for the documentation link.
    pub docs_label: &'static str,
    /// Label for the Discord invite link.
    pub discord_label: &'static str,
    /// Label for the GitHub repository link.
    pub github_label: &'static str,
    /// Note beside the GitHub URL.
    pub github_star_note: &'static str,
    /// Label for the founders email line.
    pub email_label: &'static str,
    /// Footer line pointing at `cmux --help`; `{cmd}` is styled bold.
    pub run_all_commands: &'static str,
    /// Footer line pointing at keyboard shortcuts settings; `{cmd}` is styled bold.
    pub run_edit_shortcuts: &'static str,
    /// Footer line pointing at `cmux feedback`; `{cmd}` is styled bold.
    pub run_report_bug: &'static str,
}

#[rustfmt::skip]
pub(super) fn english() -> WelcomeMessages {
    cmux_embed::packed_struct!(WelcomeMessages {
    usage: "Usage: cmux welcome [--json]\n\nShow a welcome screen with the cmux logo and the default shortcuts.\n",
    unknown_arg: "welcome: unexpected argument '{arg}'. Usage: cmux welcome [--json]",
    tagline_1: "the open source terminal",
    tagline_2: "built for coding agents",
    shortcuts_heading: "Shortcuts",
    docs_label: "Docs",
    discord_label: "Discord",
    github_label: "GitHub",
    github_star_note: "(please leave a star ⭐)",
    email_label: "Email",
    run_all_commands: "Run {cmd} for all commands.",
    run_edit_shortcuts: "Run {cmd} to edit shortcuts.",
    run_report_bug: "Run {cmd} to report a bug.",
})
}

#[rustfmt::skip]
pub(super) fn japanese() -> WelcomeMessages {
    cmux_embed::packed_struct!(WelcomeMessages {
    usage: "使い方: cmux welcome [--json]\n\ncmux のロゴと既定のショートカットを含むウェルカム画面を表示します。\n",
    unknown_arg: "welcome: 予期しない引数 '{arg}' です。使い方: cmux welcome [--json]",
    tagline_1: "オープンソースのターミナル",
    tagline_2: "コーディングエージェント向けに設計",
    shortcuts_heading: "ショートカット",
    docs_label: "ドキュメント",
    discord_label: "Discord",
    github_label: "GitHub",
    github_star_note: "(スターを付けていただけると嬉しいです ⭐)",
    email_label: "メール",
    run_all_commands: "すべてのコマンドは {cmd} を実行してください。",
    run_edit_shortcuts: "ショートカットを編集するには {cmd} を実行してください。",
    run_report_bug: "バグを報告するには {cmd} を実行してください。",
})
}
