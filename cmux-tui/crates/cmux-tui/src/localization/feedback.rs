//! `feedback` strings of the CLI catalog (English and Japanese): the usage and
//! usage errors of `cmux feedback` (`cli/feedback.rs`), in cmux Classic's words.

#[derive(Debug, PartialEq, Eq)]
pub(crate) struct FeedbackMessages {
    /// `cmux feedback --help`.
    pub usage: &'static str,
    /// A flag `feedback` does not take; `{flag}` is that word.
    pub unknown_flag: &'static str,
    /// A flag given without its value; `{flag}` is that flag.
    pub needs_value: &'static str,
    /// A send without `--email`.
    pub needs_email: &'static str,
    /// A send without `--body`, or with an empty one.
    pub needs_body: &'static str,
}

#[rustfmt::skip]
pub(super) fn english() -> FeedbackMessages {
    cmux_embed::packed_struct!(FeedbackMessages {
    usage: "Usage:\n  cmux feedback                                   Open Send Feedback in the app\n  cmux feedback --email <email> --body <text> [--image <path> ...]\n                                                  Send feedback to the cmux team without the composer\n\nUp to 10 images; paths are relative to this directory. Prints {submitted, attachment_count}.\n",
    unknown_flag: "feedback: unknown flag '{flag}'. Known flags: --email <email>, --body <text>, --image <path>",
    needs_value: "feedback: {flag} needs a value",
    needs_email: "feedback requires --email <email> when sending feedback",
    needs_body: "feedback requires --body <text> when sending feedback",
})
}

#[rustfmt::skip]
pub(super) fn japanese() -> FeedbackMessages {
    cmux_embed::packed_struct!(FeedbackMessages {
    usage: "使い方:\n  cmux feedback                                   アプリで「フィードバックを送信」を開く\n  cmux feedback --email <メール> --body <本文> [--image <パス> ...]\n                                                  作成画面を使わずに cmux チームへフィードバックを送信\n\n画像は 10 枚まで。パスはこのディレクトリからの相対パスです。{submitted, attachment_count} を表示します。\n",
    unknown_flag: "feedback: 不明なフラグ '{flag}' です。使えるフラグ: --email <メール>、--body <本文>、--image <パス>",
    needs_value: "feedback: {flag} には値が必要です",
    needs_email: "フィードバックを送信するには --email <メール> が必要です",
    needs_body: "フィードバックを送信するには --body <本文> が必要です",
})
}
