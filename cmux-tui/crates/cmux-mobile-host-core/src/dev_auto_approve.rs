//! `IPhoneDevAutoApprove`: in a tagged dev build (`com.cmuxterm.app.debug.<tag>`, DEBUG), the same
//! tag's phone app (`dev.cmux.mobile.<tag>` or the native Android package
//! `dev.cmux.android.t<tag>`) of the signed-in account pairs without the prompt;
//! a dev iPhone app asking another Mac build waits quietly, except the iPhone apps with no build space
//! (cmux Dev, Production, Demo) on a NIGHTLY, RC or release Mac, which is theirs and prompts
//! (cmux-next-ios/SECURITY.md "Dev auto-approve").

/// The launch variable that keeps the Allow prompt (`1`).
pub const APPROVE_FIRST_KEY: &str = "CMUX_NEXT_IPHONE_APPROVE_FIRST";
/// The bundle id prefix of a tagged dev iPhone app; the rest is its tag's slug.
pub const PHONE_BUNDLE_PREFIX: &str = "dev.cmux.mobile.";
/// The native package prefix of a tagged Android debug build. Gradle replaces a
/// source tag's dashes with underscores in the package id.
pub const ANDROID_PHONE_PACKAGE_PREFIX: &str = "dev.cmux.android.t";
/// The only Mac bundle ids that may auto-approve: tagged dev builds.
pub const MAC_BUNDLE_PREFIX: &str = "com.cmuxterm.app.debug.";

/// The tag of a tagged dev build: its kind is `dev`, its bundle id has the dev prefix and its tag is not empty.
pub fn dev_tag(kind: &str, bundle_id: Option<&str>, tag: Option<&str>) -> Option<String> {
    let bundle_id = bundle_id?;
    if kind != "dev"
        || !bundle_id
            .as_bytes()
            .get(..MAC_BUNDLE_PREFIX.len())
            .is_some_and(|head| head.eq_ignore_ascii_case(MAC_BUNDLE_PREFIX.as_bytes()))
    {
        return None;
    }
    tag.filter(|tag| !tag.is_empty()).map(str::to_owned)
}

/// This launch's auto-approve tag: a DEBUG binary, no `CMUX_NEXT_IPHONE_APPROVE_FIRST=1`, a tagged dev build.
pub fn auto_approve_tag(
    kind: &str,
    bundle_id: Option<&str>,
    tag: Option<&str>,
    approve_first: Option<&str>,
    debug_build: bool,
) -> Option<String> {
    if !debug_build || approve_first == Some("1") {
        return None;
    }
    dev_tag(kind, bundle_id, tag)
}

#[inline]
fn is_reserved_android_tag(tag: &str) -> bool {
    matches!(tag, "default" | "dev" | "demo" | "prod" | "android-parity")
}

/// Evaluates `f` with the parsed phone tag without heap allocation on the common ASCII path.
fn with_phone_tag<R>(kind: &str, bundle_id: Option<&str>, f: impl FnOnce(&str) -> R) -> Option<R> {
    if kind != "phone" {
        return None;
    }
    let bundle_id = bundle_id?;
    if bundle_id
        .as_bytes()
        .get(..PHONE_BUNDLE_PREFIX.len())
        .is_some_and(|head| head.eq_ignore_ascii_case(PHONE_BUNDLE_PREFIX.as_bytes()))
    {
        let rest = bundle_id.get(PHONE_BUNDLE_PREFIX.len()..)?;
        if rest.is_empty() {
            return None;
        }
        if rest.is_ascii() {
            if rest.bytes().all(|b| !b.is_ascii_uppercase()) {
                return Some(f(rest));
            }
            if rest.len() <= 80 {
                let mut stack = [0u8; 80];
                for (dst, &src) in stack.iter_mut().zip(rest.as_bytes()) {
                    *dst = src.to_ascii_lowercase();
                }
                let lowered =
                    std::str::from_utf8(stack.get(..rest.len()).unwrap_or(&[])).unwrap_or(rest);
                return Some(f(lowered));
            }
            return Some(f(&rest.to_ascii_lowercase()));
        }
        return Some(f(&rest.to_lowercase()));
    }

    // Android package ids are deliberately parsed separately from iOS bundle ids.
    // Accept only the exact lowercase package shape emitted by Gradle, then map
    // its reversible dash-to-underscore encoding back to the host tag.
    let suffix = bundle_id.strip_prefix(ANDROID_PHONE_PACKAGE_PREFIX)?;
    if !canonical_android_suffix(suffix) {
        return None;
    }
    // `canonical_android_suffix` guarantees `suffix.len() <= 64` and pure ASCII.
    let mut stack = [0u8; 64];
    for (dst, &src) in stack.iter_mut().zip(suffix.as_bytes()) {
        *dst = if src == b'_' { b'-' } else { src };
    }
    let tag = std::str::from_utf8(stack.get(..suffix.len()).unwrap_or(&[])).ok()?;
    (!is_reserved_android_tag(tag)).then(|| f(tag))
}

/// The dev iPhone app's tag of a request: nil for a machine (`kind` not `phone`), another app or none.
pub fn phone_tag(kind: &str, bundle_id: Option<&str>) -> Option<String> {
    with_phone_tag(kind, bundle_id, str::to_owned)
}

fn canonical_android_suffix(suffix: &str) -> bool {
    if suffix.is_empty() || suffix.len() > 64 {
        return false;
    }
    suffix.split('_').all(|part| {
        !part.is_empty()
            && part.bytes().all(|byte| byte.is_ascii_lowercase() || byte.is_ascii_digit())
    })
}

/// The dev iPhone app tags with no cloud build space: the Production configuration (`prod`), the shared
/// Demo build (`demo`) and cmux Dev (`dev`). Their Mac is NIGHTLY, RC or release (the space with none),
/// and these names are reserved tags (CMUX_ATTACH_RESERVED_TAGS), so no tagged dev build has them.
pub const BUILD_SPACELESS_PHONE_TAGS: [&str; 3] = ["prod", "demo", "dev"];

#[inline]
pub(crate) fn asks_quietly_for_tag(phone: Option<&str>, mac_dev_tag: Option<&str>) -> bool {
    phone.is_some_and(|phone| match mac_dev_tag {
        Some(mac) => phone != mac,
        None => !BUILD_SPACELESS_PHONE_TAGS.contains(&phone),
    })
}

#[inline]
pub(crate) fn approves_for_tag(
    phone: Option<&str>,
    auto_tag: Option<&str>,
    paired_user_id: &str,
    account_user_id: Option<&str>,
) -> bool {
    let (Some(auto_tag), Some(account)) = (auto_tag, account_user_id) else { return false };
    if account.is_empty() || paired_user_id != account {
        return false;
    }
    phone == Some(auto_tag)
}

/// Whether the request waits without prompt, banner or Dock bounce on a Mac of dev tag `mac_dev_tag`
/// (None: NIGHTLY, RC, release): a dev iPhone app of another tag, or a tagged one on a Mac with no dev
/// tag. A build-spaceless app on such a Mac prompts: that Mac is its own (Leo, 11-28: "can't connect to
/// [his NIGHTLY] on my connected iphone"; the phone only waited in Settings > Mobile).
pub fn asks_quietly(kind: &str, bundle_id: Option<&str>, mac_dev_tag: Option<&str>) -> bool {
    with_phone_tag(kind, bundle_id, |phone| asks_quietly_for_tag(Some(phone), mac_dev_tag))
        .unwrap_or(false)
}

/// `IPhoneHostService.devAutoApproves`: the auto-approve of tag `auto_tag` takes the request of the
/// account's own user (`paired_user_id`, the signed-in `account_user_id`) when its phone tag matches.
pub fn approves(
    kind: &str,
    bundle_id: Option<&str>,
    auto_tag: Option<&str>,
    paired_user_id: &str,
    account_user_id: Option<&str>,
) -> bool {
    let (Some(auto_tag), Some(account)) = (auto_tag, account_user_id) else { return false };
    if account.is_empty() || paired_user_id != account {
        return false;
    }
    with_phone_tag(kind, bundle_id, |phone| phone == auto_tag).unwrap_or(false)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn phone_tag_zero_alloc_paths_match_ios_and_android_rules() {
        assert_eq!(phone_tag("phone", Some("DEV.CMUX.MOBILE.Feat-1")), Some("feat-1".to_owned()));
        let long_tag = "A".repeat(90);
        let long_bundle = format!("dev.cmux.mobile.{long_tag}");
        assert_eq!(phone_tag("phone", Some(&long_bundle)), Some("a".repeat(90)));
        assert_eq!(
            phone_tag("phone", Some("dev.cmux.android.tmy_space_1")),
            Some("my-space-1".to_owned())
        );
        assert_eq!(phone_tag("phone", Some("dev.cmux.android.tandroid_parity")), None);
        assert_eq!(phone_tag("phone", Some("dev.cmux.android.tBadCase")), None);
        assert!(asks_quietly("phone", Some("dev.cmux.mobile.other"), Some("mine")));
        assert!(!asks_quietly("phone", Some("dev.cmux.mobile.mine"), Some("mine")));
        assert!(!asks_quietly("phone", Some("dev.cmux.mobile.prod"), None));
        assert!(approves(
            "phone",
            Some("dev.cmux.android.tmy_tag"),
            Some("my-tag"),
            "usr_1",
            Some("usr_1"),
        ));
    }
}
