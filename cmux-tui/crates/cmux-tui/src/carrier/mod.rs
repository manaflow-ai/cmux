//! Stubbed Cloud carrier module (Cloud VM crates removed).

#![allow(dead_code)]

pub(crate) fn run(_args: &[String]) -> i32 {
    eprintln!("cmux: cloud carrier is not available in this build");
    1
}

pub(crate) mod workspace {
    use std::sync::Arc;
    use std::time::Duration;

    use cmux_remote::client::WorkspaceClient;
    use zeroize::Zeroizing;

    pub(crate) struct WorkspaceSession {
        pub client: Arc<WorkspaceClient>,
    }

    impl WorkspaceSession {
        pub(crate) async fn close(self) {}
    }

    pub(crate) async fn dial_workspace(
        _machine: &str,
        _api: &str,
        _token: Zeroizing<String>,
        _team: Option<String>,
        _deadline: Duration,
    ) -> Result<WorkspaceSession, String> {
        Err("cloud carrier is not available in this build".to_owned())
    }
}
