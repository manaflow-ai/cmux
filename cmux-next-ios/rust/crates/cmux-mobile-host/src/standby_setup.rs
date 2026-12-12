//! hostd's half of starting cmux from a phone (PROTOCOL.md "Starting cmux from a phone"): the app's
//! `{"type":"standby","enabled":…}` line turns the standby key, its registration with the service and
//! `standby.json` on or off, and hostd answers `standby_state` (`standby.rs` has the files and the
//! helper's checks).

use std::path::{Path, PathBuf};
use std::sync::{Arc, OnceLock};
use std::time::Duration;

use tokio::sync::watch;

use crate::control::{self, Event};
use crate::standby::{StandbyConfig, StandbyKey};

/// What the app needs to know about the setting's state.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum State {
    On,
    Off,
    /// A short reason word: `no_standby_dir`, `no_app`, `key_failed`, `register_failed`, `write_failed`.
    Failed(&'static str),
}

impl State {
    /// A failure that passes (the service did not take the key, the key or `standby.json` could not be written):
    /// `run` tries again every 30 s while the setting is on, so the app's line says cmux keeps trying. `no_app` and
    /// `no_standby_dir` are this build's, and no retry fixes them.
    pub fn retries(&self) -> bool {
        matches!(self, Self::Failed("register_failed" | "key_failed" | "write_failed"))
    }

    pub fn event(&self, dir: Option<&Path>) -> Event {
        let (state, reason) = match self {
            Self::On => ("on", None),
            Self::Off => ("off", None),
            Self::Failed(reason) => ("failed", Some((*reason).to_owned())),
        };
        Event::StandbyState {
            state: state.to_owned(),
            reason,
            last_wake: dir.and_then(crate::standby::last_wake),
        }
    }
}

/// The service calls the setting makes, as a seam for tests.
pub trait Registry {
    fn put(&self, public_key: String) -> impl std::future::Future<Output = Result<(), String>> + Send;
    fn delete(&self) -> impl std::future::Future<Output = Result<(), String>> + Send;
}

/// Where the setting's files go and what they say.
#[derive(Debug, Clone)]
pub struct Setup {
    /// `CMUX_MOBILE_STANDBY_DIR`; none: the app predates the setting or did not send it.
    pub dir: Option<PathBuf>,
    /// The `.app` the helper opens: `CMUX_MOBILE_STANDBY_APP`, else the bundle hostd runs from.
    pub app: Option<PathBuf>,
    pub base_url: String,
    pub build_space: Option<String>,
    pub device_id: String,
}

impl Setup {
    /// hostd's setup when supervised: the folder from `CMUX_MOBILE_STANDBY_DIR` (an app that
    /// predates the setting sends none, and the setting then reports `no_standby_dir`), the app from
    /// `CMUX_MOBILE_STANDBY_APP` or the bundle hostd runs from.
    pub fn supervised(config: &crate::config::HostConfig) -> Self {
        let var = |name: &str| std::env::var_os(name).filter(|value| !value.is_empty()).map(PathBuf::from);
        Self {
            dir: var("CMUX_MOBILE_STANDBY_DIR"),
            app: var("CMUX_MOBILE_STANDBY_APP")
                .or_else(|| std::env::current_exe().ok().and_then(|exe| app_of(&exe))),
            base_url: config.base_url.clone(),
            build_space: config.build_space.as_ref().map(|space| space.as_str().to_owned()),
            device_id: config.device_id.clone(),
        }
    }

    /// The setting on: the key (made once), its registration, then `standby.json`.
    pub async fn enable<R: Registry>(
        &self,
        registry: &R,
        trust: Option<&crate::pairing::DeviceTrust>,
    ) -> State {
        let Some(dir) = &self.dir else { return State::Failed("no_standby_dir") };
        let Some(app) = &self.app else { return State::Failed("no_app") };
        let Ok(key) = StandbyKey::load_or_create(dir) else { return State::Failed("key_failed") };
        if let Err(error) = registry.put(key.public_hex()).await {
            tracing::warn!("registering the standby key failed: {error}");
            return State::Failed("register_failed");
        }
        match self.write_config(dir, app, trust) {
            Ok(()) => State::On,
            Err(error) => {
                tracing::warn!("writing standby.json failed: {error}");
                State::Failed("write_failed")
            }
        }
    }

    /// The setting off: the service forgets the key (best effort), and both files go.
    pub async fn disable<R: Registry>(&self, registry: &R) -> State {
        if let Some(dir) = &self.dir {
            let had =
                dir.join(crate::standby::KEY_FILE).exists() || dir.join(crate::standby::CONFIG_FILE).exists();
            crate::standby::clear(dir);
            if had && let Err(error) = registry.delete().await {
                tracing::info!("forgetting the standby key on the service failed: {error}");
            }
        }
        State::Off
    }

    /// The paired phones changed while the setting is on: `standby.json` follows.
    pub fn phones_changed(&self, trust: &crate::pairing::DeviceTrust) {
        if let (Some(dir), Some(app)) = (&self.dir, &self.app)
            && StandbyConfig::read(dir).is_some()
            && let Err(error) = self.write_config(dir, app, Some(trust))
        {
            tracing::warn!("rewriting standby.json failed: {error}");
        }
    }

    fn write_config(
        &self,
        dir: &Path,
        app: &Path,
        trust: Option<&crate::pairing::DeviceTrust>,
    ) -> std::io::Result<()> {
        StandbyConfig {
            version: 1,
            base_url: self.base_url.clone(),
            build_space: self.build_space.clone(),
            device_id: self.device_id.clone(),
            app: app.to_string_lossy().into_owned(),
            phones: trust.map(StandbyConfig::phones_of).unwrap_or_default(),
        }
        .write(dir)
    }
}

/// The `.app` an executable at `exe` runs from (`X.app/Contents/Resources/bin/cmux-mobile-host` → `X.app`).
pub fn app_of(exe: &Path) -> Option<PathBuf> {
    exe.ancestors().find(|path| path.extension().is_some_and(|ext| ext == "app")).map(Path::to_path_buf)
}

static REGISTERED: OnceLock<watch::Sender<bool>> = OnceLock::new();

fn registered() -> &'static watch::Sender<bool> {
    REGISTERED.get_or_init(|| watch::channel(false).0)
}

/// hostd registered this Mac with the service (`host::connect_once`): the standby key can be registered now.
pub fn mark_registered() {
    registered().send_replace(true);
}

/// The service as [`Registry`], with hostd's current access token.
struct Api {
    base_url: String,
    build_space: Option<cmux_mobile_link::BuildSpace>,
    device_id: String,
    tokens: Arc<crate::auth::Tokens>,
}

impl Api {
    async fn client(&self) -> Result<cmux_mobile_link::api::ApiClient, String> {
        let token = self.tokens.access_token().await.map_err(|error| format!("{error:#}"))?;
        Ok(cmux_mobile_link::api::ApiClient::new(&self.base_url, &token)
            .with_build_space(self.build_space.clone()))
    }
}

impl Registry for Api {
    async fn put(&self, public_key: String) -> Result<(), String> {
        let client = self.client().await?;
        client.put_standby(&self.device_id, &public_key).await.map(|_| ()).map_err(|error| error.to_string())
    }

    async fn delete(&self) -> Result<(), String> {
        let client = self.client().await?;
        client.delete_standby(&self.device_id).await.map_err(|error| error.to_string())
    }
}

/// Follows the app's `standby` line and the paired phones for the life of hostd, and tells the app
/// each state (and each new line of `wakes.jsonl`, read every 5 s while on).
pub async fn run(
    setup: Setup,
    tokens: Arc<crate::auth::Tokens>,
    build_space: Option<cmux_mobile_link::BuildSpace>,
    mut wanted: watch::Receiver<Option<bool>>,
    mut trust: watch::Receiver<Option<crate::pairing::DeviceTrust>>,
) {
    let api =
        Api { base_url: setup.base_url.clone(), build_space, device_id: setup.device_id.clone(), tokens };
    let mut registered_rx = registered().subscribe();
    let mut state: Option<State> = None;
    let mut last_wake = None;
    loop {
        let want = *wanted.borrow_and_update();
        match want {
            Some(true) if state != Some(State::On) => {
                // The Mac's device must exist on the service before its key does.
                while !*registered_rx.borrow_and_update() {
                    if registered_rx.changed().await.is_err() {
                        return;
                    }
                }
                // A copy: the watch's read guard must not live across the registration's await.
                let devices = trust.borrow().clone();
                let next = setup.enable(&api, devices.as_ref()).await;
                control::emit(&next.event(setup.dir.as_deref()));
                last_wake = setup.dir.as_deref().and_then(crate::standby::last_wake);
                let retry = next.retries();
                state = Some(next);
                if retry {
                    tokio::select! {
                        () = tokio::time::sleep(Duration::from_secs(30)) => {}
                        Ok(()) = wanted.changed() => {}
                    }
                    state = None;
                    continue;
                }
            }
            Some(false) if state != Some(State::Off) => {
                let next = setup.disable(&api).await;
                control::emit(&next.event(setup.dir.as_deref()));
                state = Some(next);
            }
            _ => {}
        }
        let on = state == Some(State::On);
        tokio::select! {
            changed = wanted.changed() => if changed.is_err() { return },
            changed = trust.changed() => {
                if changed.is_err() { return }
                if on && let Some(devices) = trust.borrow_and_update().clone() {
                    setup.phones_changed(&devices);
                }
            }
            () = tokio::time::sleep(Duration::from_secs(5)), if on => {
                let newest = setup.dir.as_deref().and_then(crate::standby::last_wake);
                if newest != last_wake {
                    last_wake = newest;
                    control::emit(&State::On.event(setup.dir.as_deref()));
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[derive(Default)]
    struct Stub {
        puts: std::sync::Mutex<Vec<String>>,
        deletes: std::sync::Mutex<u32>,
        fail: bool,
    }

    impl Registry for Stub {
        async fn put(&self, public_key: String) -> Result<(), String> {
            self.puts.lock().unwrap().push(public_key);
            if self.fail { Err("503".into()) } else { Ok(()) }
        }
        async fn delete(&self) -> Result<(), String> {
            *self.deletes.lock().unwrap() += 1;
            Ok(())
        }
    }

    fn setup(dir: &Path) -> Setup {
        Setup {
            dir: Some(dir.to_path_buf()),
            app: Some(PathBuf::from("/Applications/cmux NEXT.app")),
            base_url: "https://mobile.test".into(),
            build_space: Some("dev:tag".into()),
            device_id: "mac-1".into(),
        }
    }

    fn trust(name: &str) -> crate::pairing::DeviceTrust {
        serde_json::from_value(serde_json::json!({
            "devices": [{"id": "phone-1", "identity_key": format!("04{}", "ab".repeat(64)), "approval_key": "04", "name": name}]
        }))
        .unwrap()
    }

    #[tokio::test]
    async fn on_registers_the_key_and_writes_the_config_off_removes_both() {
        let dir = tempfile::tempdir().unwrap();
        let stub = Stub::default();
        let setup = setup(dir.path());
        assert_eq!(setup.enable(&stub, Some(&trust("Aziz's iPhone"))).await, State::On);
        let key = StandbyKey::load(dir.path()).unwrap();
        assert_eq!(*stub.puts.lock().unwrap(), vec![key.public_hex()]);
        let config = StandbyConfig::read(dir.path()).unwrap();
        assert_eq!(config.device_id, "mac-1");
        assert_eq!(config.app, "/Applications/cmux NEXT.app");
        assert_eq!(config.build_space.as_deref(), Some("dev:tag"));
        assert_eq!(config.phones[0].name, "Aziz's iPhone");
        // Again: the same key.
        assert_eq!(setup.enable(&stub, None).await, State::On);
        assert_eq!(stub.puts.lock().unwrap()[1], key.public_hex());
        // A phone renamed: the config follows.
        setup.phones_changed(&trust("Work iPhone"));
        assert_eq!(StandbyConfig::read(dir.path()).unwrap().phones[0].name, "Work iPhone");
        assert_eq!(setup.disable(&stub).await, State::Off);
        assert_eq!(*stub.deletes.lock().unwrap(), 1);
        assert!(StandbyConfig::read(dir.path()).is_none());
        assert!(StandbyKey::load(dir.path()).is_none());
        // Off again with nothing on disk asks the service nothing.
        assert_eq!(setup.disable(&stub).await, State::Off);
        assert_eq!(*stub.deletes.lock().unwrap(), 1);
        // Off, a phone change writes nothing.
        setup.phones_changed(&trust("x"));
        assert!(StandbyConfig::read(dir.path()).is_none());
    }

    #[tokio::test]
    async fn a_refused_registration_writes_no_config() {
        let dir = tempfile::tempdir().unwrap();
        let stub = Stub { fail: true, ..Stub::default() };
        assert_eq!(setup(dir.path()).enable(&stub, None).await, State::Failed("register_failed"));
        assert!(
            StandbyConfig::read(dir.path()).is_none(),
            "the helper holds no socket for an unregistered key"
        );
    }

    #[tokio::test]
    async fn says_what_is_missing() {
        let dir = tempfile::tempdir().unwrap();
        let stub = Stub::default();
        let no_dir = Setup { dir: None, ..setup(dir.path()) };
        assert_eq!(no_dir.enable(&stub, None).await, State::Failed("no_standby_dir"));
        let no_app = Setup { app: None, ..setup(dir.path()) };
        assert_eq!(no_app.enable(&stub, None).await, State::Failed("no_app"));
        assert!(stub.puts.lock().unwrap().is_empty());
    }

    #[test]
    fn finds_the_app_hostd_runs_from() {
        assert_eq!(
            app_of(Path::new("/Applications/cmux NEXT.app/Contents/Resources/bin/cmux-mobile-host")),
            Some(PathBuf::from("/Applications/cmux NEXT.app"))
        );
        assert_eq!(app_of(Path::new("/usr/local/bin/cmux-mobile-host")), None);
    }

    #[test]
    fn only_failures_that_pass_are_retried() {
        for reason in ["register_failed", "key_failed", "write_failed"] {
            assert!(State::Failed(reason).retries(), "{reason}");
        }
        for state in [State::Failed("no_app"), State::Failed("no_standby_dir"), State::On, State::Off] {
            assert!(!state.retries(), "{state:?}");
        }
    }

    #[test]
    fn the_state_line() {
        let dir = tempfile::tempdir().unwrap();
        assert_eq!(
            serde_json::to_string(&State::Failed("no_app").event(Some(dir.path()))).unwrap(),
            r#"{"type":"standby_state","state":"failed","reason":"no_app","last_wake":null}"#
        );
        crate::standby::append_wake(
            dir.path(),
            &crate::standby::WakeRecord {
                at_ms: 7,
                phone_device_id: "p".into(),
                name: "Aziz's iPhone".into(),
                result: crate::standby::WakeResult::Starting,
                reason: None,
            },
        )
        .unwrap();
        assert_eq!(
            serde_json::to_string(&State::On.event(Some(dir.path()))).unwrap(),
            r#"{"type":"standby_state","state":"on","reason":null,"last_wake":{"atMs":7,"phoneDeviceId":"p","name":"Aziz's iPhone","result":"starting","reason":null}}"#
        );
    }
}
