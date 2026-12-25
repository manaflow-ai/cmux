//! Privacy and billing choices for `cmux chat` and `cmux agents chat new`.

use acpmux::cli::command_new::MissingInferenceFeature;

#[derive(Debug, PartialEq, Eq)]
pub(crate) struct Messages {
    pub usage: &'static str,
    pub invalid: &'static str,
    pub wrong_harness: &'static str,
    pub unsupported: &'static str,
    pub old_daemon: &'static str,
    pub create_failed: &'static str,
}

pub(super) const ENGLISH: Messages = Messages {
    usage: "For cmux models, choose --inference-mode free (shared data, requires prior consent),\n\
            free_zdr (free zero data retention trial), or zdr (paid zero data retention).\n\
            Local example  cmux chat --on here --harness cmux --inference-mode free -- 'Hello'\n\
            Cloud example  cmux chat --on here --harness cloud-v2 --model claude/particle-ai/particle-1 --inference-mode free -- 'Hello'",
    invalid: "Give --inference-mode once with free, free_zdr, or zdr.",
    wrong_harness: "--inference-mode requires --harness cmux, cmux-models, or cloud-v2.",
    unsupported: "This machine launcher cannot carry --inference-mode. Use --on here with --harness cmux for local chats or --harness cloud-v2 for Cloud.",
    old_daemon: MissingInferenceFeature::ENGLISH,
    create_failed: "Could not start the chat. {error}",
};

pub(super) const JAPANESE: Messages = Messages {
    usage: "cmux モデルでは --inference-mode に free（データ共有、事前の同意が必要）、\n\
            free_zdr（データを保持しない無料トライアル）、zdr（データを保持しない有料枠）のいずれかを指定します。\n\
            ローカルの例  cmux chat --on here --harness cmux --inference-mode free -- 'こんにちは'\n\
            Cloud の例  cmux chat --on here --harness cloud-v2 --model claude/particle-ai/particle-1 --inference-mode free -- 'こんにちは'",
    invalid: "--inference-mode に free、free_zdr、zdr のいずれかを一度だけ指定してください。",
    wrong_harness: "--inference-mode には --harness cmux、cmux-models、cloud-v2 のいずれかが必要です。",
    unsupported: "このマシンの起動方法では --inference-mode を渡せません。--on here とともに、ローカルでは --harness cmux、Cloud では --harness cloud-v2 を指定してください。",
    old_daemon: MissingInferenceFeature::JAPANESE,
    create_failed: "チャットを開始できませんでした。{error}",
};
