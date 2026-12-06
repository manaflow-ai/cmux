use std::sync::OnceLock;

/// Language labels carried by a TUI action definition (implemented on `cmux_tui::config::Action`).
pub trait ActionLabels: Copy {
    fn label_en(self) -> &'static str;
    fn label_ja(self) -> &'static str;
}

mod agent_wrapper;
mod agents_doctor;
mod app_control;
mod attach;
mod attention;
mod auth_handoff;
mod auth_token;
mod automation;
mod billing;
mod browser;
mod cli_connection;
mod config;
mod copy_mode;
mod feedback;
mod foreign_viewport;
mod graphics;
mod host_share;
mod layout;
mod live_code;
mod local_server;
mod machine_agent;
mod menu;
mod notification_banners;
mod pairing;
mod pane_cli;
mod remote;
mod remote_client;
mod runtime;
mod sandbox_run;
mod server_mount;
mod session;
mod session_reset;
mod shortcuts;
mod sidebar;
mod skew;
mod startup;
mod terminal;
mod terminal_input;
pub mod terminal_respawn;
mod update_notice;

pub use agent_wrapper::AgentWrapperMessages;
pub use agents_doctor::AgentsDoctorMessages;
pub use app_control::{
    AppControlMessages, ChatMemoryMessages, NightlyMessages, PerfDoctorMessages, RecordMessages,
    ShareMessages, TryMessages, VersionLabels,
};
pub use attach::AttachMessages;
pub use attention::AttentionMessages;
pub use auth_handoff::AuthHandoffMessages;
pub use auth_token::AuthTokenMessages;
pub use automation::AutomationMessages;
pub use billing::BillingMessages;
pub use browser::BrowserMessages;
pub use cli_connection::CliConnectionMessages;
pub use config::ConfigMessages;
pub use copy_mode::CopyModeMessages;
pub use feedback::FeedbackMessages;
pub use foreign_viewport::ForeignViewportMessages;
pub use graphics::GraphicsMessages;
pub use layout::LayoutMessages;
pub use live_code::LiveCodeMessages;
pub use local_server::{AsEnsureFailureKind, EnsureFailureKind, LocalServerMessages};
pub use machine_agent::MachineAgentMessages;
pub use menu::MenuMessages;
pub use notification_banners::NotificationBannersMessages;
pub use pairing::PairingMessages;
pub use pane_cli::PaneCliMessages;
pub use remote::RemoteMessages;
pub use remote_client::RemoteClientMessages;
pub use runtime::RuntimeMessages;
pub use sandbox_run::SandboxRunMessages;
pub use server_mount::server_mount;
pub use session::SessionMessages;
pub use session_reset::SessionResetMessages;
pub use shortcuts::ShortcutMessages;
pub use sidebar::SidebarMessages;
pub use skew::SkewMessages;
pub use startup::StartupMessages;
pub use terminal::TerminalMessages;
pub use terminal_input::TerminalInputMessages;
pub use update_notice::UpdateNoticeMessages;

const FOREIGN_VIEWPORT_HINT_CAPACITY: usize = 64;

/// The English update notice strings, for tests that check both languages.
pub fn update_notice_english() -> &'static UpdateNoticeMessages {
    &update_notice::ENGLISH
}

pub fn update_notice_japanese() -> &'static UpdateNoticeMessages {
    &update_notice::JAPANESE
}

/// `cmux attach --help`, naming the program the way it was run.
pub fn attach_help() -> String {
    catalog().attach.help.replace("{program}", &cmux_tui_support::program_name::BIN.to_string())
}

/// Format a dollar amount with two decimals and thousands separators.
/// Non-finite or negative inputs render as zero so a bad upstream number
/// can never produce a misleading readout.
pub fn format_usd(amount: f64) -> String {
    let amount = if amount.is_finite() && amount > 0.0 { amount } else { 0.0 };
    let cents = (amount * 100.0).round() as u64;
    let whole = cents / 100;
    let fraction = cents % 100;
    let digits = whole.to_string();
    let mut grouped = String::with_capacity(digits.len() + digits.len() / 3);
    for (index, digit) in digits.chars().enumerate() {
        if index > 0 && (digits.len() - index).is_multiple_of(3) {
            grouped.push(',');
        }
        grouped.push(digit);
    }
    format!("${grouped}.{fraction:02}")
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ForeignViewportHint {
    bytes: [u8; FOREIGN_VIEWPORT_HINT_CAPACITY],
    len: usize,
}

impl ForeignViewportHint {
    pub fn as_str(&self) -> &str {
        std::str::from_utf8(&self.bytes[..self.len])
            .expect("foreign viewport hint is assembled from UTF-8 strings and ASCII digits")
    }
}

const fn decimal_width(mut value: u16) -> usize {
    let mut width = 1;
    while value >= 10 {
        value /= 10;
        width += 1;
    }
    width
}

#[derive(Debug, PartialEq, Eq)]
pub struct Catalog {
    japanese: bool,
    pub startup: StartupMessages,
    pub local_server: LocalServerMessages,
    pub skew: SkewMessages,
    pub terminal_input: TerminalInputMessages,
    pub pairing: PairingMessages,
    pub pane_cli: PaneCliMessages,
    pub foreign_viewport: ForeignViewportMessages,
    pub graphics: GraphicsMessages,
    pub terminal: TerminalMessages,
    pub session: SessionMessages,
    pub session_reset: SessionResetMessages,
    pub machine_agent: MachineAgentMessages,
    pub menu: MenuMessages,
    pub shortcuts: ShortcutMessages,
    pub copy_mode: CopyModeMessages,
    pub browser: BrowserMessages,
    pub layout: LayoutMessages,
    pub runtime: RuntimeMessages,
    pub remote_client: RemoteClientMessages,
    pub remote: RemoteMessages,
    pub config: ConfigMessages,
    pub attach: AttachMessages,
    pub attention: AttentionMessages,
    pub notification_banners: NotificationBannersMessages,
    pub feedback: FeedbackMessages,
    pub cli_connection: CliConnectionMessages,
    pub sidebar: SidebarMessages,
    pub agent_wrapper: AgentWrapperMessages,
    pub agents_doctor: AgentsDoctorMessages,
    pub host_share: host_share::Messages,
    pub app_control: AppControlMessages,
    pub automation: AutomationMessages,
    pub billing: BillingMessages,
    pub auth_token: AuthTokenMessages,
    pub auth_handoff: AuthHandoffMessages,
    pub live_code: LiveCodeMessages,
    pub sandbox_run: SandboxRunMessages,
    pub update_notice: UpdateNoticeMessages,
}

impl Catalog {
    /// Whether this is the Japanese catalog, for help text built in code.
    pub fn is_japanese(&self) -> bool {
        self.japanese
    }

    pub fn action_label(&self, action: impl ActionLabels) -> &'static str {
        if self.japanese { action.label_ja() } else { action.label_en() }
    }
}

static ENGLISH: Catalog = Catalog {
    japanese: false,
    automation: automation::ENGLISH,
    billing: billing::ENGLISH,
    auth_token: auth_token::ENGLISH,
    auth_handoff: auth_handoff::ENGLISH,
    live_code: live_code::ENGLISH,
    sandbox_run: sandbox_run::ENGLISH,
    update_notice: update_notice::ENGLISH,
    app_control: app_control::ENGLISH,
    agent_wrapper: agent_wrapper::ENGLISH,
    agents_doctor: agents_doctor::ENGLISH,
    host_share: host_share::ENGLISH,
    startup: startup::ENGLISH,
    terminal_input: terminal_input::ENGLISH,
    local_server: local_server::ENGLISH,
    skew: skew::ENGLISH,
    pairing: pairing::ENGLISH,
    pane_cli: pane_cli::ENGLISH,
    foreign_viewport: foreign_viewport::ENGLISH,
    graphics: graphics::ENGLISH,
    terminal: terminal::ENGLISH,
    session: session::ENGLISH,
    session_reset: session_reset::ENGLISH,
    machine_agent: machine_agent::ENGLISH,
    menu: menu::ENGLISH,
    shortcuts: shortcuts::ENGLISH,
    copy_mode: copy_mode::ENGLISH,
    browser: browser::ENGLISH,
    layout: layout::ENGLISH,
    runtime: runtime::ENGLISH,
    remote_client: remote_client::ENGLISH,
    remote: remote::ENGLISH,
    config: config::ENGLISH,
    attach: attach::ENGLISH,
    attention: attention::ENGLISH,
    notification_banners: notification_banners::ENGLISH,
    feedback: feedback::ENGLISH,
    cli_connection: cli_connection::ENGLISH,
    sidebar: sidebar::ENGLISH,
};

static JAPANESE: Catalog = Catalog {
    japanese: true,
    automation: automation::JAPANESE,
    billing: billing::JAPANESE,
    auth_token: auth_token::JAPANESE,
    auth_handoff: auth_handoff::JAPANESE,
    live_code: live_code::JAPANESE,
    sandbox_run: sandbox_run::JAPANESE,
    update_notice: update_notice::JAPANESE,
    app_control: app_control::JAPANESE,
    agent_wrapper: agent_wrapper::JAPANESE,
    agents_doctor: agents_doctor::JAPANESE,
    host_share: host_share::JAPANESE,
    startup: startup::JAPANESE,
    terminal_input: terminal_input::JAPANESE,
    local_server: local_server::JAPANESE,
    skew: skew::JAPANESE,
    pairing: pairing::JAPANESE,
    pane_cli: pane_cli::JAPANESE,
    foreign_viewport: foreign_viewport::JAPANESE,
    graphics: graphics::JAPANESE,
    terminal: terminal::JAPANESE,
    session: session::JAPANESE,
    session_reset: session_reset::JAPANESE,
    machine_agent: machine_agent::JAPANESE,
    menu: menu::JAPANESE,
    shortcuts: shortcuts::JAPANESE,
    copy_mode: copy_mode::JAPANESE,
    browser: browser::JAPANESE,
    layout: layout::JAPANESE,
    runtime: runtime::JAPANESE,
    remote_client: remote_client::JAPANESE,
    remote: remote::JAPANESE,
    config: config::JAPANESE,
    attach: attach::JAPANESE,
    attention: attention::JAPANESE,
    notification_banners: notification_banners::JAPANESE,
    feedback: feedback::JAPANESE,
    cli_connection: cli_connection::JAPANESE,
    sidebar: sidebar::JAPANESE,
};

pub fn catalog() -> &'static Catalog {
    static CATALOG: OnceLock<&'static Catalog> = OnceLock::new();
    CATALOG.get_or_init(|| {
        catalog_for_settings(cmux_tui_support::feature_flags::settings().as_ref(), &system_locale())
    })
}

/// The catalog for `app.language` in a settings document when it names a
/// shipped locale, else for the environment's `locale`.
pub fn catalog_for_settings(
    settings: Option<&serde_json::Value>,
    locale: &str,
) -> &'static Catalog {
    let chosen = settings.and_then(cmux_config::language::from_settings);
    catalog_for_locale(cmux_config::language::resolve(chosen, &[locale]))
}

pub fn catalog_for_locale(locale: &str) -> &'static Catalog {
    if locale.to_ascii_lowercase().starts_with("ja") { &JAPANESE } else { &ENGLISH }
}

fn system_locale() -> String {
    std::env::var("LC_ALL")
        .or_else(|_| std::env::var("LC_MESSAGES"))
        .or_else(|_| std::env::var("LANG"))
        .unwrap_or_default()
}

#[cfg(test)]
mod tests;
