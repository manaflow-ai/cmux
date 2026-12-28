use std::sync::{LazyLock, OnceLock};

use crate::config::Action;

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
pub(crate) mod terminal_respawn;
mod update_notice;
mod welcome;

pub(crate) use agent_wrapper::AgentWrapperMessages;
pub(crate) use agents_doctor::AgentsDoctorMessages;
pub(crate) use app_control::{
    AppControlMessages, ChatMemoryMessages, NightlyMessages, PerfDoctorMessages, RecordMessages,
    ShareMessages, TryMessages, VersionLabels,
};
pub(crate) use attach::AttachMessages;
pub(crate) use attention::AttentionMessages;
pub(crate) use auth_handoff::AuthHandoffMessages;
pub(crate) use auth_token::AuthTokenMessages;
pub(crate) use automation::AutomationMessages;
pub(crate) use billing::BillingMessages;
pub(crate) use browser::BrowserMessages;
pub(crate) use cli_connection::CliConnectionMessages;
pub(crate) use config::ConfigMessages;
pub(crate) use copy_mode::CopyModeMessages;
pub(crate) use feedback::FeedbackMessages;
pub(crate) use foreign_viewport::ForeignViewportMessages;
pub(crate) use graphics::GraphicsMessages;
pub(crate) use layout::LayoutMessages;
pub(crate) use live_code::LiveCodeMessages;
pub(crate) use local_server::LocalServerMessages;
pub(crate) use machine_agent::MachineAgentMessages;
pub(crate) use menu::MenuMessages;
pub(crate) use notification_banners::NotificationBannersMessages;
pub(crate) use pairing::PairingMessages;
pub(crate) use pane_cli::PaneCliMessages;
pub(crate) use remote::RemoteMessages;
pub(crate) use remote_client::RemoteClientMessages;
pub(crate) use runtime::RuntimeMessages;
pub(crate) use sandbox_run::SandboxRunMessages;
pub(crate) use server_mount::server_mount;
pub(crate) use session::SessionMessages;
pub(crate) use session_reset::SessionResetMessages;
pub(crate) use shortcuts::ShortcutMessages;
pub(crate) use sidebar::SidebarMessages;
pub(crate) use skew::SkewMessages;
pub(crate) use startup::StartupMessages;
pub(crate) use terminal::TerminalMessages;
pub(crate) use terminal_input::TerminalInputMessages;
pub(crate) use update_notice::UpdateNoticeMessages;
pub(crate) use welcome::WelcomeMessages;

const FOREIGN_VIEWPORT_HINT_CAPACITY: usize = 64;

/// The English update notice strings, for tests that check both languages.
#[cfg(test)]
pub(crate) fn update_notice_english() -> &'static UpdateNoticeMessages {
    static EN: std::sync::OnceLock<UpdateNoticeMessages> = std::sync::OnceLock::new();
    EN.get_or_init(update_notice::english)
}

#[cfg(test)]
pub(crate) fn update_notice_japanese() -> &'static UpdateNoticeMessages {
    static JA: std::sync::OnceLock<UpdateNoticeMessages> = std::sync::OnceLock::new();
    JA.get_or_init(update_notice::japanese)
}

/// `cmux attach --help`, naming the program the way it was run.
pub(crate) fn attach_help() -> String {
    catalog().attach.help.replace("{program}", &crate::cli::BIN.to_string())
}

/// Format a dollar amount with two decimals and thousands separators.
/// Non-finite or negative inputs render as zero so a bad upstream number
/// can never produce a misleading readout.
pub(crate) fn format_usd(amount: f64) -> String {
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
pub(crate) struct ForeignViewportHint {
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
pub(crate) struct Catalog {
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
    pub welcome: WelcomeMessages,
}

impl Catalog {
    /// Whether this is the Japanese catalog, for help text built in code.
    pub fn is_japanese(&self) -> bool {
        self.japanese
    }

    pub fn action_label(&self, action: Action) -> &'static str {
        let definition = action.definition();
        if self.japanese { definition.label_ja } else { definition.label_en }
    }
}

static ENGLISH: LazyLock<Catalog> = LazyLock::new(|| Catalog {
    japanese: false,
    automation: automation::english(),
    billing: billing::english(),
    auth_token: auth_token::english(),
    auth_handoff: auth_handoff::english(),
    live_code: live_code::english(),
    sandbox_run: sandbox_run::english(),
    update_notice: update_notice::english(),
    welcome: welcome::english(),
    app_control: app_control::english(),
    agent_wrapper: agent_wrapper::english(),
    agents_doctor: agents_doctor::english(),
    host_share: host_share::english(),
    startup: startup::english(),
    terminal_input: terminal_input::english(),
    local_server: local_server::english(),
    skew: skew::english(),
    pairing: pairing::english(),
    pane_cli: pane_cli::english(),
    foreign_viewport: foreign_viewport::english(),
    graphics: graphics::english(),
    terminal: terminal::english(),
    session: session::english(),
    session_reset: session_reset::english(),
    machine_agent: machine_agent::english(),
    menu: menu::english(),
    shortcuts: shortcuts::english(),
    copy_mode: copy_mode::english(),
    browser: browser::english(),
    layout: layout::english(),
    runtime: runtime::english(),
    remote_client: remote_client::english(),
    remote: remote::english(),
    config: config::english(),
    attach: attach::english(),
    attention: attention::english(),
    notification_banners: notification_banners::english(),
    feedback: feedback::english(),
    cli_connection: cli_connection::english(),
    sidebar: sidebar::english(),
});

static JAPANESE: LazyLock<Catalog> = LazyLock::new(|| Catalog {
    japanese: true,
    automation: automation::japanese(),
    billing: billing::japanese(),
    auth_token: auth_token::japanese(),
    auth_handoff: auth_handoff::japanese(),
    live_code: live_code::japanese(),
    sandbox_run: sandbox_run::japanese(),
    update_notice: update_notice::japanese(),
    welcome: welcome::japanese(),
    app_control: app_control::japanese(),
    agent_wrapper: agent_wrapper::japanese(),
    agents_doctor: agents_doctor::japanese(),
    host_share: host_share::japanese(),
    startup: startup::japanese(),
    terminal_input: terminal_input::japanese(),
    local_server: local_server::japanese(),
    skew: skew::japanese(),
    pairing: pairing::japanese(),
    pane_cli: pane_cli::japanese(),
    foreign_viewport: foreign_viewport::japanese(),
    graphics: graphics::japanese(),
    terminal: terminal::japanese(),
    session: session::japanese(),
    session_reset: session_reset::japanese(),
    machine_agent: machine_agent::japanese(),
    menu: menu::japanese(),
    shortcuts: shortcuts::japanese(),
    copy_mode: copy_mode::japanese(),
    browser: browser::japanese(),
    layout: layout::japanese(),
    runtime: runtime::japanese(),
    remote_client: remote_client::japanese(),
    remote: remote::japanese(),
    config: config::japanese(),
    attach: attach::japanese(),
    attention: attention::japanese(),
    notification_banners: notification_banners::japanese(),
    feedback: feedback::japanese(),
    cli_connection: cli_connection::japanese(),
    sidebar: sidebar::japanese(),
});

pub(crate) fn catalog() -> &'static Catalog {
    static CATALOG: OnceLock<&'static Catalog> = OnceLock::new();
    CATALOG.get_or_init(|| {
        catalog_for_settings(crate::feature_flags::settings().as_ref(), &system_locale())
    })
}

/// The catalog for `app.language` in a settings document when it names a
/// shipped locale, else for the environment's `locale`.
pub(crate) fn catalog_for_settings(
    settings: Option<&serde_json::Value>,
    locale: &str,
) -> &'static Catalog {
    let chosen = settings.and_then(cmux_config::language::from_settings);
    catalog_for_locale(cmux_config::language::resolve(chosen, &[locale]))
}

pub(crate) fn catalog_for_locale(locale: &str) -> &'static Catalog {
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
