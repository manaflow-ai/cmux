//! [`WebFetch`], the self-update's real [`Fetch`]: R2 and the build controller.
use super::{Fetch, profile_token};
use futures::future::BoxFuture;

/// A GET with no redirects, a timeout and a body cap, through the crate's
/// reqwest and aws-lc-rs rustls provider (X25519MLKEM768, as `catalog/fetch.rs`).
pub(super) struct WebFetch {
    /// Refuse plain http: the R2 files and the binaries the controller's
    /// presigned URLs point at are HTTPS. The controller itself is plain
    /// http on the tailnet.
    https_only: bool,
    /// The whole request's limit, and the connect's.
    timeout: std::time::Duration,
    connect_timeout: std::time::Duration,
    /// Send this host's cmux-ci profile token ([`profile_token`]): the
    /// controller answers a tagged host that sends none 401 ("carries no
    /// client tag"), as it did a tagged server host's every artifact lookup.
    profile_token: bool,
}

/// R2: the channel file and every binary download.
pub(super) const R2_FETCH: WebFetch = WebFetch {
    https_only: true,
    timeout: std::time::Duration::from_secs(600),
    connect_timeout: std::time::Duration::from_secs(30),
    profile_token: false,
};

/// The build controller's marker and artifact lookup: small answers, so a
/// controller that is down costs the timer seconds, not minutes.
pub(super) const CONTROLLER_FETCH: WebFetch = WebFetch {
    https_only: false,
    timeout: std::time::Duration::from_secs(10),
    connect_timeout: std::time::Duration::from_secs(5),
    profile_token: true,
};

impl WebFetch {
    async fn body(&self, url: &str, max: usize) -> Result<Vec<u8>, String> {
        let _ = rustls::crypto::aws_lc_rs::default_provider().install_default();
        let mut builder = crate::happy_dial::http_client();
        if self.profile_token {
            builder = builder.no_proxy(); // a token never goes through an http_proxy
        }
        let client = builder
            .https_only(self.https_only)
            .redirect(reqwest::redirect::Policy::none())
            .timeout(self.timeout)
            .connect_timeout(self.connect_timeout)
            .user_agent(concat!("acpmux/", env!("CARGO_PKG_VERSION")))
            .build()
            .map_err(|e| e.to_string())?;
        let mut request = client.get(url);
        if self.profile_token
            && let Some(token) = profile_token::for_url(url)
        {
            request = request.bearer_auth(token);
        }
        let mut response = request.send().await.map_err(|e| e.to_string())?;
        let status = response.status().as_u16();
        if status != 200 {
            return Err(format!("the server answered {status}"));
        }
        let over = || format!("the body is above the {max} byte limit");
        if response.content_length().is_some_and(|n| n > max as u64) {
            return Err(over());
        }
        let mut body = Vec::new();
        while let Some(chunk) = response.chunk().await.map_err(|e| e.to_string())? {
            if body.len() + chunk.len() > max {
                return Err(over());
            }
            body.extend_from_slice(&chunk);
        }
        Ok(body)
    }
}

impl Fetch for WebFetch {
    fn get<'a>(&'a self, url: &'a str, max: usize) -> BoxFuture<'a, Result<Vec<u8>, String>> {
        Box::pin(self.body(url, max))
    }
}
